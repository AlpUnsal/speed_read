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
        #endif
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
#endif
