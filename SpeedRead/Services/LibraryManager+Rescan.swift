import Foundation

// Lives in its own file because LibraryManager.swift is also compiled into
// the extensions, which don't include the parsers / ChapterRescanner.
// MARK: - Chapter Re-scan

extension LibraryManager {

    enum RescanOutcome: Equatable {
        case updated(chapters: Int, usedOriginalFile: Bool)
        case alreadyUpToDate
        case failed
    }

    /// Re-detects chapters for a library book with the current parsers,
    /// keeping the reader's place. Runs in the background; progress and the
    /// result are published through `rescanStatus`.
    func rescanChapters(documentId: UUID) {
        if case .running = rescanStatus { return }
        // The re-scan maps positions with the current tokenizer, so the
        // stored indices must be current first.
        if needsTokenizationMigration(documentId) { migrateTokenizationNow(documentId: documentId) }
        guard let doc = documents.first(where: { $0.id == documentId }) else { return }
        // Make sure the plan starts from the latest saved position.
        forceSave()
        guard let text = loadContent(for: documentId) else {
            rescanStatus = .finished(title: "Couldn't Re-scan", message: "This book's text couldn't be read, so nothing was changed.")
            return
        }
        rescanStatus = .running(name: doc.name)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = ChapterRescanner.plan(for: doc, storedText: text)
            DispatchQueue.main.async {
                guard let self else { return }
                let outcome = self.applyRescan(result)
                self.rescanStatus = .finished(title: Self.rescanTitle(outcome), message: Self.rescanMessage(outcome))
            }
        }
    }

    /// Synchronous variant for the DEBUG harness. Must be called on main.
    func rescanChaptersNow(documentId: UUID) -> (outcome: RescanOutcome, plan: ChapterRescanner.Plan?) {
        if needsTokenizationMigration(documentId) { migrateTokenizationNow(documentId: documentId) }
        guard let doc = documents.first(where: { $0.id == documentId }),
              let text = loadContent(for: documentId) else { return (.failed, nil) }
        let result = ChapterRescanner.plan(for: doc, storedText: text)
        let plan = try? result.get()
        return (applyRescan(result), plan)
    }

    private static func rescanTitle(_ outcome: RescanOutcome) -> String {
        switch outcome {
        case .updated: return "Chapters Updated"
        case .alreadyUpToDate: return "Already Up to Date"
        case .failed: return "Couldn't Re-scan"
        }
    }

    private static func rescanMessage(_ outcome: RescanOutcome) -> String {
        switch outcome {
        case .updated(let chapters, _):
            let found = chapters == 1 ? "1 section" : "\(chapters) sections"
            return "Found \(found). Your place in the book hasn't changed."
        case .alreadyUpToDate:
            return "This book's chapters are already current."
        case .failed:
            return "Your place couldn't be matched safely in the re-scanned text, so nothing was changed."
        }
    }

    private func applyRescan(_ result: Result<ChapterRescanner.Plan, ChapterRescanner.Failure>) -> RescanOutcome {
        guard case .success(let plan) = result else { return .failed }
        if plan.isNoOp { return .alreadyUpToDate }
        return commitRescan(plan) ? .updated(chapters: plan.navigationPoints.count, usedOriginalFile: plan.usedOriginalFile) : .failed
    }

    /// Applies a plan. Crash-safe ordering:
    /// 1. new text goes to a NEW revision file (the old file is untouched),
    /// 2. library.json is written atomically pointing at it — the commit,
    /// 3. the old revision file is pruned on the next launch.
    /// A crash before 2 leaves the old library + old file intact.
    private func commitRescan(_ plan: ChapterRescanner.Plan) -> Bool {
        guard let index = documents.firstIndex(where: { $0.id == plan.documentId }) else { return false }
        let original = documents[index]
        // The book was read (or replaced) while the plan was being made.
        guard original.currentWordIndex == plan.expectedWordIndex,
              original.totalWords == plan.expectedTotalWords else { return false }

        var updated = original
        var newFile: URL?
        if let text = plan.newText {
            let revision = (original.contentRevision ?? 0) + 1
            guard let url = contentFileURL(for: plan.documentId, revision: revision) else { return false }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                print("Re-scan: failed to write new content: \(error)")
                return false
            }
            newFile = url
            updated.contentRevision = revision
            let words = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            let lead = words.prefix(12).joined(separator: " ")
            updated.excerpt = lead.count > 60 ? String(lead.prefix(60)) + "..." : lead
        }
        updated.navigationPoints = plan.navigationPoints
        updated.figureAnnotations = plan.figureAnnotations
        updated.positionHistory = plan.positionHistory
        updated.currentWordIndex = plan.currentWordIndex
        updated.totalWords = plan.totalWords
        // Plans are always built with the current tokenizer (a re-scan first
        // migrates the book — see rescanChapters).
        updated.tokenizerVersion = TextTokenizer.currentVersion
        if plan.usedOriginalFile { updated.parserVersion = DocumentParser.currentVersion }

        // The progress checkpoint still holds the OLD index and wins on next
        // launch if it's newer than lastReadDate — make sure it can't.
        if let checkpoint = loadProgressCheckpoints().first(where: { $0.id == plan.documentId }),
           checkpoint.lastReadDate > updated.lastReadDate {
            updated.lastReadDate = checkpoint.lastReadDate
        }

        documents[index] = updated
        // A pending debounced save holds a pre-rescan snapshot; drop it and
        // wait out any in-flight write so it can't land after the commit.
        saveWorkItem?.cancel()
        saveQueue.sync {}
        guard writeDocumentsToDisk() else {
            documents[index] = original
            if let newFile { try? FileManager.default.removeItem(at: newFile) }
            return false
        }
        removeProgressCheckpoint(for: plan.documentId)
        if plan.newText != nil {
            ThumbnailManager.shared.clearThumbnail(for: plan.documentId)
        }
        return true
    }

    private func writeDocumentsToDisk() -> Bool {
        guard let url = libraryFileURL else { return false }
        do {
            let data = try JSONEncoder().encode(documents)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return true
        } catch {
            print("Re-scan: failed to save library: \(error)")
            return false
        }
    }

    private func removeProgressCheckpoint(for documentId: UUID) {
        guard let url = checkpointFileURL else { return }
        var checkpoints = loadProgressCheckpoints()
        let before = checkpoints.count
        checkpoints.removeAll { $0.id == documentId }
        guard checkpoints.count != before, let data = try? JSONEncoder().encode(checkpoints) else { return }
        try? data.write(to: url, options: [.atomic])
    }
}

// MARK: - Tokenizer migration

/// When `TextTokenizer.currentVersion` changes how text splits into words
/// (e.g. v2 keeps ellipses with their word), every stored word index of an
/// older book — position, chapters, history, figures — would point a few
/// words off. These re-map them exactly (by source position, see
/// `TextTokenizer.indexMap`), with no user action:
/// - in the background shortly after launch, one book at a time;
/// - right before a book opens, if the background pass hasn't reached it;
/// - before a chapter re-scan.
/// The text itself never changes. Commits go through `commitRescan`, so the
/// same crash-safety and "book moved meanwhile → refuse" rules apply.
extension LibraryManager {

    /// Books already tried this launch (a refused commit is retried next
    /// launch rather than in a loop), and callers waiting on a book whose
    /// re-map is running. Main thread only.
    private static var tokenizationAttempted = Set<UUID>()
    private static var tokenizationWaiters: [UUID: [() -> Void]] = [:]

    /// True while a book's stored indices still need re-mapping — including
    /// while its re-map is running, so the reader never opens it mid-way.
    func needsTokenizationMigration(_ documentId: UUID) -> Bool {
        guard let doc = documents.first(where: { $0.id == documentId }),
              (doc.tokenizerVersion ?? 1) < TextTokenizer.currentVersion else { return false }
        return !Self.tokenizationAttempted.contains(documentId) || Self.tokenizationWaiters[documentId] != nil
    }

    /// Re-maps one book synchronously. Main thread.
    @discardableResult
    func migrateTokenizationNow(documentId: UUID) -> Bool {
        guard needsTokenizationMigration(documentId), Self.tokenizationWaiters[documentId] == nil,
              let doc = documents.first(where: { $0.id == documentId }) else { return false }
        Self.tokenizationAttempted.insert(documentId)
        guard let text = loadContent(for: documentId) else { return false }
        return commitTokenization(Self.tokenizationPlan(for: doc, text: text))
    }

    /// Re-maps one book off the main thread; `completion` runs on main once
    /// it's done (immediately if nothing to do; after the running re-map if
    /// one is already in flight).
    func migrateTokenization(documentId: UUID, completion: @escaping () -> Void) {
        guard needsTokenizationMigration(documentId) else { completion(); return }
        if Self.tokenizationWaiters[documentId] != nil {
            Self.tokenizationWaiters[documentId]?.append(completion)
            return
        }
        Self.tokenizationAttempted.insert(documentId)
        guard let doc = documents.first(where: { $0.id == documentId }),
              let text = loadContent(for: documentId) else { completion(); return }
        Self.tokenizationWaiters[documentId] = [completion]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let plan = Self.tokenizationPlan(for: doc, text: text)
            DispatchQueue.main.async {
                self?.commitTokenization(plan)
                let waiters = Self.tokenizationWaiters.removeValue(forKey: documentId) ?? []
                waiters.forEach { $0() }
            }
        }
    }

    /// Background pass over every book that needs it, one at a time.
    func migrateAllTokenizationInBackground() {
        guard let next = documents.first(where: { needsTokenizationMigration($0.id) }) else {
            // Positions are current — now books whose text can be improved.
            upgradeTextFromOriginalsInBackground()
            return
        }
        migrateTokenization(documentId: next.id) { [weak self] in
            self?.migrateAllTokenizationInBackground()
        }
    }

    @discardableResult
    private func commitTokenization(_ plan: ChapterRescanner.Plan) -> Bool {
        guard let index = documents.firstIndex(where: { $0.id == plan.documentId }),
              (documents[index].tokenizerVersion ?? 1) < TextTokenizer.currentVersion else { return false }
        if plan.isNoOp {
            // No ellipses (or nothing else that splits differently): every
            // index is unchanged, just record the version.
            documents[index].tokenizerVersion = TextTokenizer.currentVersion
            saveDocumentsAsync()
            return true
        }
        let ok = commitRescan(plan)
        print("Tokenizer migration \(ok ? "done" : "refused"): \(documents[index].name) \(plan.expectedTotalWords) → \(plan.totalWords) words; \"\(plan.positionBefore)\" → \"\(plan.positionAfter)\"")
        return ok
    }

    /// Pure: safe off the main thread.
    static func tokenizationPlan(for doc: ReadingDocument, text: String) -> ChapterRescanner.Plan {
        let fromVersion = doc.tokenizerVersion ?? 1
        let (map, newCount) = TextTokenizer.indexMap(for: text, fromVersion: fromVersion)
        let oldCount = map.count
        func start(_ i: Int) -> Int {
            guard newCount > 0, i > 0 else { return 0 }
            return i < oldCount ? map[i] : newCount - 1
        }
        // Exclusive ends: the end of the book stays the end of the book.
        func end(_ i: Int) -> Int { i >= oldCount ? newCount : start(i) }

        let nav = doc.navigationPoints.map {
            NavigationPoint(id: $0.id, title: $0.title, wordStartIndex: start($0.wordStartIndex),
                            wordEndIndex: end($0.wordEndIndex), type: $0.type, level: $0.level)
        }
        let figures = doc.figureAnnotations.map {
            FigureAnnotation(id: $0.id, wordIndex: start($0.wordIndex), caption: $0.caption, imageFileName: $0.imageFileName)
        }
        let history = doc.positionHistory.map {
            PositionSnapshot(id: $0.id, wordIndex: start($0.wordIndex), date: $0.date, kind: $0.kind,
                             sectionLabel: $0.sectionLabel, snippet: $0.snippet)
        }
        // Finished stays finished.
        let finished = doc.currentWordIndex > 0 && doc.currentWordIndex >= doc.totalWords - 1
        let position = finished ? max(newCount - 1, 0) : start(doc.currentWordIndex)

        let identity = newCount == oldCount && map.enumerated().allSatisfy { $0.offset == $0.element }
        let words = identity ? [] : TextTokenizer.tokenizeParagraphs(text).words
        let oldWords = identity ? [] : TextTokenizer.tokenizeParagraphs(text, version: fromVersion).words
        return ChapterRescanner.Plan(
            documentId: doc.id,
            expectedWordIndex: doc.currentWordIndex,
            expectedTotalWords: doc.totalWords,
            newText: nil,
            navigationPoints: nav,
            figureAnnotations: figures,
            positionHistory: history,
            currentWordIndex: position,
            totalWords: newCount,
            usedOriginalFile: false,
            isNoOp: identity && newCount == doc.totalWords,
            positionBefore: ChapterRescanner.snippet(oldWords, at: doc.currentWordIndex),
            positionAfter: ChapterRescanner.snippet(words, at: position)
        )
    }
}

// MARK: - Text upgrade from original files

/// Books imported before a parser improvement (DocumentParser.currentVersion)
/// keep the text the parser of the day produced. When the original file is
/// still reachable (opened from Files / a linked folder), it's re-parsed in
/// the background and swapped in through `commitRescan` — same crash-safety,
/// position matching and "book moved meanwhile → refuse" rules as a re-scan.
/// Only committed when the new text actually gains something (currently:
/// superscripts/subscripts); otherwise the book is just stamped. The book
/// open in the reader is never touched; it's picked up after it closes.
extension LibraryManager {

    private static var textUpgradeRunning = false
    private static let upgradableExtensions: Set<String> = ["pdf", "epub", "docx", "rtf"]

    func upgradeTextFromOriginalsInBackground() {
        guard !Self.textUpgradeRunning else { return }
        // Indices must be in the current tokenization before mapping.
        let candidates = documents.filter {
            ($0.parserVersion ?? 1) < DocumentParser.currentVersion
                && $0.id != openDocumentId
                && !Self.textUpgradeSkipped.contains($0.id)
                && !needsTokenizationMigration($0.id)
        }
        guard let doc = candidates.first else { return }

        guard let bookmark = doc.sourceBookmark,
              Self.upgradableExtensions.contains(Self.bookmarkExtension(bookmark) ?? ""),
              let text = loadContent(for: doc.id) else {
            stampParserVersion(doc.id)
            upgradeTextFromOriginalsInBackground()
            return
        }
        Self.textUpgradeRunning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = ChapterRescanner.plan(for: doc, storedText: text, originalOnly: true)
            DispatchQueue.main.async {
                Self.textUpgradeRunning = false
                guard let self else { return }
                switch result {
                case .success(let plan) where plan.newText.map({ Self.gainsRaisedText(old: text, new: $0) }) == true:
                    if self.openDocumentId == doc.id {
                        // Opened meanwhile: leave it pending; the pass resumes
                        // when the reader closes (readerClosed hook).
                        break
                    }
                    let ok = self.commitRescan(plan)
                    print("Text upgrade \(ok ? "done" : "refused"): \(doc.name) \(plan.expectedTotalWords) → \(plan.totalWords) words; \"\(plan.positionBefore)\" → \"\(plan.positionAfter)\"")
                    // Refused = read meanwhile; try again next launch.
                    if !ok { Self.textUpgradeSkipped.insert(doc.id) }
                default:
                    // Nothing gained, file gone, or position not found:
                    // keep the book as it is.
                    switch result {
                    case .failure(let failure): print("Text upgrade skipped: \(doc.name) (\(failure))")
                    case .success: print("Text upgrade skipped: \(doc.name) (nothing gained)")
                    }
                    self.stampParserVersion(doc.id)
                }
                self.upgradeTextFromOriginalsInBackground()
            }
        }
    }

    private static var textUpgradeSkipped = Set<UUID>()

    private func stampParserVersion(_ id: UUID) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[index].parserVersion = DocumentParser.currentVersion
        saveDocumentsAsync()
    }

    private static func bookmarkExtension(_ bookmark: Data) -> String? {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 bookmarkDataIsStale: &isStale) else { return nil }
        return url.pathExtension.lowercased()
    }

    /// The re-parse adds superscript/subscript characters the stored text lacks.
    static func gainsRaisedText(old: String, new: String) -> Bool {
        if new.contains(RaisedText.mark) && !old.contains(RaisedText.mark) { return true }
        return RaisedText.characterCount(in: new) > RaisedText.characterCount(in: old)
    }
}
