import SwiftUI
import UIKit
import os

/// Memory + disk cache for Explore's book covers.
///
/// `AsyncImage` doesn't cache beyond the small shared URLCache, so covers were
/// re-downloaded every time a lazy carousel cell was recycled. Here covers are
/// decoded off the main thread, kept in memory and on disk, requested once
/// even when several views ask at the same time, and fetched through
/// `GutenbergMirror` so a 503 from gutenberg.org falls back to the mirror.
final class CoverImageCache: @unchecked Sendable {
    static let shared = CoverImageCache()

    private let memory: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 300
        return cache
    }()
    private let directory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("ExploreCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var inFlight: [URL: Task<UIImage?, Never>] = [:]
        var missing: Set<URL> = []   // 404s etc. — don't retry this session
    }

    /// Synchronous memory lookup, so recycled cells render without a flash.
    func cached(_ url: URL) -> UIImage? {
        memory.object(forKey: url as NSURL)
    }

    func isKnownMissing(_ url: URL) -> Bool {
        state.withLock { $0.missing.contains(url) }
    }

    func image(for url: URL, priority: TaskPriority = .userInitiated) async -> UIImage? {
        if let hit = cached(url) { return hit }
        let task: Task<UIImage?, Never> = state.withLock { s in
            if let existing = s.inFlight[url] { return existing }
            if s.missing.contains(url) { return Task { nil } }
            let t = Task.detached(priority: priority) { [self] in await self.load(url) }
            s.inFlight[url] = t
            return t
        }
        return await task.value
    }

    func prefetch(_ urls: [URL]) {
        for url in urls where cached(url) == nil {
            Task.detached(priority: .utility) { _ = await self.image(for: url, priority: .utility) }
        }
    }

    private func load(_ url: URL) async -> UIImage? {
        defer { state.withLock { _ = $0.inFlight.removeValue(forKey: url) } }
        let file = directory.appendingPathComponent(Self.fileName(for: url))

        if let data = try? Data(contentsOf: file), let image = await Self.decode(data) {
            memory.setObject(image, forKey: url as NSURL)
            return image
        }
        do {
            let data = try await GutenbergMirror.data(from: url, timeout: 12)
            guard let image = await Self.decode(data) else { throw URLError(.cannotDecodeContentData) }
            memory.setObject(image, forKey: url as NSURL)
            try? data.write(to: file, options: .atomic)
            return image
        } catch {
            if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                state.withLock { _ = $0.missing.insert(url) }
            }
            return nil
        }
    }

    private static func decode(_ data: Data) async -> UIImage? {
        guard let image = UIImage(data: data) else { return nil }
        return await image.byPreparingForDisplay() ?? image
    }

    private static func fileName(for url: URL) -> String {
        let raw = (url.host ?? "") + url.path
        return raw.map { $0.isLetter || $0.isNumber || $0 == "." ? String($0) : "_" }.joined()
    }
}

/// A book cover that loads through `CoverImageCache`.
struct CoverImage<Placeholder: View, Fallback: View>: View {
    let url: URL?
    @ViewBuilder let placeholder: () -> Placeholder
    @ViewBuilder let fallback: () -> Fallback

    @State private var image: UIImage?
    @State private var failed = false

    init(url: URL?,
         @ViewBuilder placeholder: @escaping () -> Placeholder,
         @ViewBuilder fallback: @escaping () -> Fallback) {
        self.url = url
        self.placeholder = placeholder
        self.fallback = fallback
        _image = State(initialValue: url.flatMap { CoverImageCache.shared.cached($0) })
        _failed = State(initialValue: url.map { CoverImageCache.shared.isKnownMissing($0) } ?? true)
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if failed {
                fallback()
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url else { failed = true; return }
            if let hit = CoverImageCache.shared.cached(url) { image = hit; return }
            if let loaded = await CoverImageCache.shared.image(for: url) {
                image = loaded
            } else if !Task.isCancelled {
                failed = true
            }
        }
    }
}
