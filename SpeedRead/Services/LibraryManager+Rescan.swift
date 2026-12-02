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
