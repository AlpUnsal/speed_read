import SwiftUI

class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        return OrientationManager.orientationLock
    }
}

@main
struct AxiloApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if DEBUG
        ParserDumpHarness.runIfRequested()
        RescanHarness.runIfRequested()
        LegacyImportHarness.runIfRequested()
        #endif
        // Re-map saved positions of books stored with an older tokenizer.
        // Delayed so it never competes with launch; a book opened before
        // the pass reaches it is re-mapped on open (ContentView).
        let library = LibraryManager.shared
        library.readerPreparation = (
            needs: { library.needsTokenizationMigration($0) },
            run: { library.migrateTokenization(documentId: $0, completion: $1) }
        )
        // Then (same pass) re-read books whose original file is reachable
        // when the current parser gets more out of it; the open book waits
        // until the reader closes.
        library.readerClosed = { library.upgradeTextFromOriginalsInBackground() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            library.migrateAllTokenizationInBackground()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    LibraryManager.shared.processSharedInbox()
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                LibraryManager.shared.forceSave()
            }
        }
    }
}

#if DEBUG
/// Debug-only: when launched with AXILO_PARSE_IN / AXILO_PARSE_OUT env vars,
/// parses every document in the input folder, writes one JSON dump per file
/// (text head, total words, navigation points) and exits. Used to regression-
/// test the parsers against a corpus from the simulator.
enum ParserDumpHarness {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let inDir = env["AXILO_PARSE_IN"], let outDir = env["AXILO_PARSE_OUT"] else { return }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let only = env["AXILO_PARSE_ONLY"].flatMap { $0.isEmpty ? nil : $0 }
        let files: [String]
        do { files = try fm.contentsOfDirectory(atPath: inDir).sorted() } catch {
            print("HARNESS list error: \(error)"); exit(1)
        }
        print("HARNESS files: \(files.count) only=\(only ?? "-")")
        for name in files where only == nil || name.contains(only!) {
            let url = URL(fileURLWithPath: inDir).appendingPathComponent(name)
            let start = Date()
            print("HARNESS parsing \(name)")
            guard let result = DocumentParser.parseWithNavigation(url: url) else {
                try? "{\"file\":\"\(name)\",\"error\":\"parse failed\"}".write(toFile: outDir + "/" + name + ".json", atomically: true, encoding: .utf8)
                continue
            }
            let doc = TextTokenizer.tokenizeParagraphs(result.text)
            let words = doc.words
            func snippet(_ i: Int, _ n: Int = 10) -> String {
                guard i >= 0, i < words.count else { return "" }
                return words[i..<min(words.count, i + n)].joined(separator: " ")
            }
            let points: [[String: Any]] = result.navigationPoints.map { p in
                ["title": p.title, "level": p.level ?? 0, "start": p.wordStartIndex, "end": p.wordEndIndex,
                 "type": p.type.rawValue, "words": p.wordCount, "at": snippet(p.wordStartIndex)]
            }
            let json: [String: Any] = [
                "file": name,
                "title": result.title ?? "",
                "totalWords": words.count,
                "seconds": Date().timeIntervalSince(start),
                "head": snippet(0, 40),
                "tail": snippet(max(0, words.count - 30), 30),
                "nav": points
            ]
            if env["AXILO_PARSE_TEXT"] != nil {
                try? result.text.write(toFile: outDir + "/" + name + ".txt", atomically: true, encoding: .utf8)
            }
            if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: outDir + "/" + name + ".json"))
            }
        }
        exit(0)
    }
}

/// Upgrade test for "Re-scan Chapters" on an existing library.
/// SIMCTL_CHILD_AXILO_RESCAN_ALL=1 → re-scan every book, then re-scan again
/// (must be a no-op), write Documents/rescan_report.json, exit.
/// SIMCTL_CHILD_AXILO_VERIFY=1 → after a normal launch (checkpoint merge +
/// stale-file pruning), dump positions and content files, exit.
/// Debug-only: simulates books imported by an older parser, to test the
/// background text upgrade. AXILO_LEGACY_IMPORT=<dir of originals> and
/// AXILO_LEGACY_TEXT=<dir with "<file>.txt" = the old parser's text>: each
/// original is added with a bookmark to it but the OLD text, parserVersion 1,
/// and the position 40% in. Then exits; the next normal launch upgrades them.
enum LegacyImportHarness {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let inDir = env["AXILO_LEGACY_IMPORT"], let textDir = env["AXILO_LEGACY_TEXT"] else { return }
        let lm = LibraryManager.shared
        let files = (try? FileManager.default.contentsOfDirectory(atPath: inDir).sorted()) ?? []
        for name in files {
            let url = URL(fileURLWithPath: inDir).appendingPathComponent(name)
            guard let oldText = try? String(contentsOfFile: textDir + "/" + name + ".txt", encoding: .utf8),
                  let bookmark = try? url.bookmarkData() else { print("LEGACY skip \(name)"); continue }
            let pages = PageChunker.createPages(from: oldText)
            var doc = lm.addDocument(name: name, content: oldText, sourceBookmark: bookmark, navigationPoints: pages)
            let total = TextTokenizer.tokenizeParagraphs(oldText).words.count
            doc.totalWords = total
            doc.currentWordIndex = total * 2 / 5
            doc.parserVersion = 1
            if let i = lm.documents.firstIndex(where: { $0.id == doc.id }) { lm.documents[i] = doc }
            print("LEGACY added \(name) \(doc.currentWordIndex)/\(total)")
        }
        lm.forceSave()
        exit(0)
    }
}

enum RescanHarness {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        if env["AXILO_RESCAN_ALL"] == "1" { rescanAll() }
        if env["AXILO_VERIFY"] == "1" { verify() }
    }

    private static func words(_ id: UUID) -> [String] {
        guard let text = LibraryManager.shared.loadContent(for: id) else { return [] }
        return TextTokenizer.tokenizeParagraphs(text).words
    }

    private static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }
    }

    private static func rescanAll() {
        let lm = LibraryManager.shared
        var report: [[String: Any]] = []
        for doc in lm.documents.sorted(by: { $0.name < $1.name }) {
            let oldWords = words(doc.id)
            let before = ChapterRescanner.snippet(oldWords, at: doc.currentWordIndex)
            let oldHistory = doc.positionHistory.map { ChapterRescanner.snippet(oldWords, at: $0.wordIndex) }
            let start = Date()
            let (outcome, plan) = lm.rescanChaptersNow(documentId: doc.id)
            let seconds = Date().timeIntervalSince(start)
            guard let after = lm.documents.first(where: { $0.id == doc.id }) else { continue }
            let newWords = words(doc.id)
            let afterSnippet = ChapterRescanner.snippet(newWords, at: after.currentWordIndex)
            let newHistory = after.positionHistory.map { ChapterRescanner.snippet(newWords, at: $0.wordIndex) }
            let second = lm.rescanChaptersNow(documentId: doc.id).outcome
            report.append([
                "name": doc.name,
                "outcome": "\(outcome)",
                "secondPass": "\(second)",
                "seconds": (seconds * 10).rounded() / 10,
                "usedOriginalFile": plan?.usedOriginalFile ?? false,
                "revision": after.contentRevision ?? 0,
                "index": "\(doc.currentWordIndex)/\(doc.totalWords) -> \(after.currentWordIndex)/\(after.totalWords)",
                "contentWordsMatch": newWords.count == after.totalWords,
                "before": before,
                "after": afterSnippet,
                "samePlace": norm(before) == norm(afterSnippet),
                "historySame": zip(oldHistory, newHistory).map { norm($0) == norm($1) },
                "historyCount": "\(doc.positionHistory.count) -> \(after.positionHistory.count)",
                "chapters": "\(doc.navigationPoints.count) -> \(after.navigationPoints.count)",
                "oldTitles": doc.navigationPoints.prefix(6).map(\.title),
                "newTitles": after.navigationPoints.prefix(8).map { "\(String(repeating: "  ", count: max(0, ($0.level ?? 1) - 1)))\($0.title)" }
            ])
        }
        write(report, "rescan_report.json")
        exit(0)
    }

    private static func verify() {
        let lm = LibraryManager.shared
        let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.alpunsal.axilo")!
            .appendingPathComponent("Content")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let report: [[String: Any]] = lm.documents.sorted(by: { $0.name < $1.name }).map { doc in
            let w = words(doc.id)
            return [
                "name": doc.name,
                "index": "\(doc.currentWordIndex)/\(doc.totalWords)",
                "contentWordsMatch": w.count == doc.totalWords,
                "revision": doc.contentRevision ?? 0,
                "files": files.filter { $0.hasPrefix(doc.id.uuidString) }.sorted(),
                "at": ChapterRescanner.snippet(w, at: doc.currentWordIndex)
            ]
        }
        write(report, "verify_report.json")
        exit(0)
    }

    private static func write(_ report: [[String: Any]], _ name: String) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url)
        }
        print("RESCAN HARNESS wrote \(url.path)")
    }
}
#endif
