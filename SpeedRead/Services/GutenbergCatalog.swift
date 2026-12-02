import Foundation
import os

// MARK: - Mirror fallback

/// www.gutenberg.org rate-limits automated clients with long 503 blocks
/// (`retry-after: 21600`). Every file it serves also lives on the PGLAF
/// mirror, so requests that fail on the primary host retry there — and after
/// one failure the primary is skipped for a while so later requests don't pay
/// for the failed round trip again.
enum GutenbergMirror {
    static let primaryHost = "www.gutenberg.org"
    static let mirrorHost = "gutenberg.pglaf.org"

    private static let primaryFailedAt = OSAllocatedUnfairLock<Date?>(initialState: nil)
    private static let primaryCooldown: TimeInterval = 10 * 60

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20      // idle timeout between packets
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    /// The mirror's copy of a gutenberg.org URL, or nil if there isn't one.
    static func mirrorURL(for url: URL) -> URL? {
        guard let host = url.host?.lowercased(), host == primaryHost || host == "gutenberg.org" else { return nil }
        let path = url.path
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = mirrorHost

        if path.hasPrefix("/cache/") {
            comps.path = path
            return comps.url
        }
        // /ebooks/{id}.{format} → /cache/epub/{id}/pg{id}{suffix}
        guard path.hasPrefix("/ebooks/") else { return nil }
        let file = String(path.dropFirst("/ebooks/".count))
        guard let dot = file.firstIndex(of: "."), let id = Int(file[..<dot]) else { return nil }
        let format = String(file[file.index(after: dot)...])
        let suffix: String
        switch format {
        case "epub3.images": suffix = "-images-3.epub"
        case "epub.images": suffix = "-images.epub"
        case "epub.noimages", "epub": suffix = ".epub"
        case "txt.utf-8", "txt": suffix = ".txt"
        default: return nil
        }
        comps.path = "/cache/epub/\(id)/pg\(id)\(suffix)"
        return comps.url
    }

    /// GETs `url`, falling back to the mirror when gutenberg.org fails.
    /// Only a 200 counts as success.
    static func data(from url: URL, timeout: TimeInterval = 20) async throws -> Data {
        let mirror = mirrorURL(for: url)
        let skipPrimary: Bool = {
            guard mirror != nil else { return false }
            return primaryFailedAt.withLock { at in
                guard let at else { return false }
                return Date().timeIntervalSince(at) < primaryCooldown
            }
        }()

        if !skipPrimary {
            do {
                return try await get(url, timeout: timeout)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                guard let mirror else { throw error }
                primaryFailedAt.withLock { $0 = Date() }
                return try await get(mirror, timeout: timeout)
            }
        }
        return try await get(mirror!, timeout: timeout)
    }

    private static func get(_ url: URL, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

// MARK: - Local catalog

/// Gutendex answers anything that isn't already in Cloudflare's cache in
/// 50–200 s, or fails outright (503/524), so live search against it can't feel
/// responsive. Instead Explore searches Project Gutenberg's own catalog
/// (`pg_catalog.csv.gz`, ~5.6 MB, refreshed monthly) locally: download once,
/// keep a compact copy on disk, and match every keystroke in memory.
actor GutenbergCatalog {
    static let shared = GutenbergCatalog()

    /// Parsed CSV row (only lives during download/processing).
    struct Entry: Sendable {
        let id: Int32
        let title: String
        let author: String       // first author, Gutendex style ("Last, First")
        let titleKey: String     // folded for matching
        let authorKey: String
        let tagKey: String       // subjects + bookshelves, folded
    }

    /// In-memory search index. All folded keys live in one contiguous byte
    /// buffer — `title 0x01 authors 0x01 tags 0x0A` per book — so the first
    /// query token is a single `memmem` sweep over the whole catalog instead
    /// of 60k+ small string searches.
    struct Index: Sendable {
        var ids: [Int32] = []
        var titles: [String] = []
        var authors: [String] = []
        var buffer: [UInt8] = []
        var starts: [Int32] = []        // count + 1 (sentinel = buffer.count)
        var authorStarts: [Int32] = []
        var tagStarts: [Int32] = []
        var count: Int { ids.count }

        mutating func append(id: Int32, title: String, author: String, titleKey: some Sequence<UInt8>,
                             authorKey: some Sequence<UInt8>, tagKey: some Sequence<UInt8>) {
            ids.append(id); titles.append(title); authors.append(author)
            starts.append(Int32(buffer.count))
            buffer.append(contentsOf: titleKey); buffer.append(0x01)
            authorStarts.append(Int32(buffer.count))
            buffer.append(contentsOf: authorKey); buffer.append(0x01)
            tagStarts.append(Int32(buffer.count))
            buffer.append(contentsOf: tagKey); buffer.append(0x0A)
        }

        mutating func finish() { starts.append(Int32(buffer.count)) }
    }

    private static let remoteURL = URL(string: "https://www.gutenberg.org/cache/epub/feeds/pg_catalog.csv.gz")!
    private static let maxAge: TimeInterval = 30 * 24 * 3600
    private static let fileName = "catalog_v1.tsv"

    private var index = Index()
    private var prepareTask: Task<Bool, Never>?
    private var downloadTask: Task<Bool, Never>?
    private var refreshStarted = false

    // Incremental narrowing: typing "dick" → "dicke" only rescans prior matches.
    private var lastTokens: [String] = []
    private var lastMatches: [Int32] = []

    private static var fileURL: URL { ExploreStorage.directory.appendingPathComponent(fileName) }

    /// Makes sure the processed catalog is on disk, downloading it if
    /// needed, without loading it into memory.
    func ensureDownloaded() async -> Bool {
        if FileManager.default.fileExists(atPath: Self.fileURL.path) {
            refreshIfStale()
            return true
        }
        if let downloadTask { return await downloadTask.value }
        let task = Task.detached(priority: .utility) { await GutenbergCatalog.download() }
        downloadTask = task
        let ok = await task.value
        downloadTask = nil
        return ok
    }

    /// Loads the search index into memory (~20 MB), downloading the catalog
    /// first if needed. Returns whether it's usable. Safe to call repeatedly.
    func prepare() async -> Bool {
        if index.count > 0 { return true }
        if let prepareTask { return await prepareTask.value }
        let task = Task<Bool, Never> {
            guard await self.ensureDownloaded() else { return false }
            let loaded = await Task.detached(priority: .userInitiated) {
                GutenbergCatalog.loadProcessed(from: GutenbergCatalog.fileURL)
            }.value
            guard let loaded, loaded.count > 0 else { return false }
            self.install(loaded)
            return true
        }
        prepareTask = task
        let ok = await task.value
        prepareTask = nil
        return ok
    }

    /// Frees the in-memory index (e.g. on a memory warning); the next
    /// `prepare()` reloads it from disk.
    func purge() {
        install(Index())
    }

    private func install(_ new: Index) {
        index = new
        lastTokens = []
        lastMatches = []
    }

    private func refreshIfStale() {
        guard !refreshStarted else { return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: Self.fileURL.path)
        let modified = attrs?[.modificationDate] as? Date ?? .distantPast
        guard Date().timeIntervalSince(modified) > Self.maxAge else { return }
        refreshStarted = true
        Task.detached(priority: .background) {
            guard await GutenbergCatalog.download() else { return }
            await self.reloadIfLoaded()
        }
    }

    private func reloadIfLoaded() async {
        guard index.count > 0 else { return }
        let fresh = await Task.detached(priority: .background) {
            GutenbergCatalog.loadProcessed(from: GutenbergCatalog.fileURL)
        }.value
        if let fresh, fresh.count > 0, index.count > 0 { install(fresh) }
    }

    // MARK: Search

    func search(_ query: String, popularity: [Int: Int], limit: Int = 60) -> [GutenbergBook] {
        let tokens = Self.tokenize(query)
        guard !tokens.isEmpty, index.count > 0 else { return [] }

        // Every match of the new query also matched the previous one if each
        // previous token is contained in the corresponding new token.
        let narrowing = !lastTokens.isEmpty && lastTokens.count <= tokens.count
            && zip(lastTokens, tokens).allSatisfy { $1.contains($0) }
        let byLength = tokens.map { Array($0.utf8) }.sorted { $0.count > $1.count }
        let phrase = Array(tokens.joined(separator: " ").utf8)
        let idx = index

        let result: [Int32]? = idx.buffer.withUnsafeBufferPointer { buf -> [Int32]? in
            guard let base = buf.baseAddress else { return nil }

            func find(_ token: [UInt8], in e: Int) -> Int? {
                let lo = Int(idx.starts[e]), hi = Int(idx.starts[e + 1])
                return token.withUnsafeBufferPointer { t in
                    guard let hit = memmem(base + lo, hi - lo, t.baseAddress!, t.count) else { return nil }
                    return UnsafeRawPointer(hit) - UnsafeRawPointer(base)
                }
            }

            // 1. Candidates: narrow the previous result, or sweep the whole
            //    buffer for the longest (most selective) token.
            var candidates: [Int32] = []
            if narrowing {
                candidates = lastMatches
            } else {
                let token = byLength[0]
                token.withUnsafeBufferPointer { t in
                    var pos = 0
                    let n = buf.count
                    var hits = 0
                    while pos < n, let hit = memmem(base + pos, n - pos, t.baseAddress!, t.count) {
                        let off = Int32(UnsafeRawPointer(hit) - UnsafeRawPointer(base))
                        // Binary search for the book containing this offset.
                        var lo = 0, hi = idx.count - 1
                        while lo < hi {
                            let mid = (lo + hi + 1) / 2
                            if idx.starts[mid] <= off { lo = mid } else { hi = mid - 1 }
                        }
                        candidates.append(Int32(lo))
                        pos = Int(idx.starts[lo + 1])     // one hit per book is enough
                        hits += 1
                        if hits & 0xFF == 0, Task.isCancelled { return }
                    }
                }
            }
            if Task.isCancelled { return nil }

            // 2. Keep books containing every token.
            let rest = narrowing ? byLength : Array(byLength.dropFirst())
            if !rest.isEmpty {
                candidates = candidates.filter { e in rest.allSatisfy { find($0, in: Int(e)) != nil } }
            }
            return candidates
        }
        guard let matches = result, !Task.isCancelled else { return [] }
        lastTokens = tokens
        lastMatches = matches

        // 3. Rank: popularity first (Gutendex download counts where known,
        //    otherwise early ebook numbers — the long-established classics),
        //    then match quality; tag-only matches sink below title/author ones.
        var scored: [(score: Double, e: Int)] = []
        scored.reserveCapacity(matches.count)
        idx.buffer.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!
            for m in matches {
                let e = Int(m)
                let start = Int(idx.starts[e]), authorStart = Int(idx.authorStarts[e]), tagStart = Int(idx.tagStarts[e])
                var score = 0.0
                var authorHits = 0
                var weak = false
                for t in byLength {
                    let off: Int = t.withUnsafeBufferPointer { tp in
                        let hit = memmem(base + start, Int(idx.starts[e + 1]) - start, tp.baseAddress!, tp.count)!
                        return UnsafeRawPointer(hit) - UnsafeRawPointer(base)
                    }
                    if off < authorStart - 1 {
                        score += 3
                        if off == start || !Self.isAlnum(buf[off - 1]) { score += 2 }
                    } else if off < tagStart - 1 {
                        score += 3
                        authorHits += 1
                    } else {
                        score += 0.5
                        weak = true
                    }
                }
                if authorHits == byLength.count { score += 8 }
                let titleLength = authorStart - 1 - start
                if titleLength >= phrase.count, memcmp(base + start, phrase, phrase.count) == 0 {
                    score += titleLength == phrase.count ? 15 : 6
                } else if tokens.count > 1, phrase.withUnsafeBufferPointer({ p in
                    memmem(base + start, titleLength, p.baseAddress!, p.count) != nil
                }) {
                    score += 4
                }
                let id = Int(idx.ids[e])
                if let downloads = popularity[id] {
                    score += log10(Double(downloads) + 1) * 10
                } else {
                    score += max(0, 5 - log10(Double(id))) * 6
                }
                if weak { score -= 15 }
                scored.append((score, e))
            }
        }

        let top = scored.count > limit
            ? Array(scored.sorted { $0.score != $1.score ? $0.score > $1.score : idx.ids[$0.e] < idx.ids[$1.e] }.prefix(limit))
            : scored.sorted { $0.score != $1.score ? $0.score > $1.score : idx.ids[$0.e] < idx.ids[$1.e] }
        return top.map { Self.book(at: $0.e, in: idx, popularity: popularity) }
    }

    private static func isAlnum(_ c: UInt8) -> Bool {
        (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c >= 0x80
    }

    private static func book(at e: Int, in idx: Index, popularity: [Int: Int]) -> GutenbergBook {
        let id = Int(idx.ids[e])
        let tagBytes = idx.buffer[Int(idx.tagStarts[e])..<(Int(idx.starts[e + 1]) - 1)]
        let tags = String(decoding: tagBytes, as: UTF8.self).components(separatedBy: "; ").filter { !$0.isEmpty }
        return GutenbergBook(
            id: id,
            title: idx.titles[e],
            authors: idx.authors[e].isEmpty ? [] : [GutenbergAuthor(name: idx.authors[e], birthYear: nil, deathYear: nil)],
            formats: [
                "application/epub+zip": "https://www.gutenberg.org/ebooks/\(id).epub3.images",
                "text/plain; charset=utf-8": "https://www.gutenberg.org/ebooks/\(id).txt.utf-8",
                "image/jpeg": "https://www.gutenberg.org/cache/epub/\(id)/pg\(id).cover.medium.jpg",
            ],
            downloadCount: popularity[id] ?? 0,
            subjects: tags,
            bookshelves: nil
        )
    }

    // MARK: Text helpers

    static func fold(_ s: String) -> String {
        if s.utf8.allSatisfy({ $0 < 0x80 }) { return s.lowercased() }
        return s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }

    static func tokenize(_ query: String) -> [String] {
        fold(query).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    // MARK: Download + parse

    /// Downloads, parses and writes the processed catalog file.
    private static func download() async -> Bool {
        do {
            let gz = try await GutenbergMirror.data(from: remoteURL, timeout: 30)
            guard let csv = gunzip(gz) else { return false }
            let parsed = parseCSV(csv)
            guard parsed.count > 1000 else { return false }
            writeProcessed(parsed, to: fileURL)
            return true
        } catch {
            return false
        }
    }

    /// Strips the gzip wrapper and inflates the raw DEFLATE stream
    /// (`NSData.CompressionAlgorithm.zlib` is raw DEFLATE, RFC 1951).
    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var pos = 10
        if flags & 0x04 != 0 {                      // FEXTRA
            guard pos + 2 <= bytes.count else { return nil }
            pos += 2 + (Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8))
        }
        if flags & 0x08 != 0 { while pos < bytes.count, bytes[pos] != 0 { pos += 1 }; pos += 1 }  // FNAME
        if flags & 0x10 != 0 { while pos < bytes.count, bytes[pos] != 0 { pos += 1 }; pos += 1 }  // FCOMMENT
        if flags & 0x02 != 0 { pos += 2 }           // FHCRC
        guard pos < bytes.count - 8 else { return nil }
        let deflate = Data(bytes[pos..<(bytes.count - 8)])
        return try? (deflate as NSData).decompressed(using: .zlib) as Data
    }

    /// Columns: Text#,Type,Issued,Title,Language,Authors,Subjects,LoCC,Bookshelves.
    /// Keeps English texts only.
    static func parseCSV(_ data: Data) -> [Entry] {
        var out: [Entry] = []
        out.reserveCapacity(70_000)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var fields: [String] = []
            fields.reserveCapacity(9)
            var field: [UInt8] = []
            field.reserveCapacity(512)
            var inQuotes = false
            var isHeader = true
            var i = 0
            let n = b.count

            func endRecord() {
                defer { fields.removeAll(keepingCapacity: true) }
                if isHeader { isHeader = false; return }
                guard fields.count >= 9, fields[1] == "Text",
                      fields[4].split(separator: ";").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "en" }),
                      let id = Int32(fields[0]) else { return }
                let title = fields[3]
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: ": ")
                let author = gutendexAuthor(fields[5])
                var tags = fields[6]
                if !fields[8].isEmpty {
                    tags += (tags.isEmpty ? "" : "; ") + fields[8].replacingOccurrences(of: "Category: ", with: "")
                }
                out.append(Entry(id: id, title: title, author: author,
                                 titleKey: fold(title), authorKey: fold(fields[5]), tagKey: fold(tags)))
            }

            while i < n {
                let c = b[i]
                if inQuotes {
                    if c == 0x22 {
                        if i + 1 < n, b[i + 1] == 0x22 { field.append(0x22); i += 1 } else { inQuotes = false }
                    } else {
                        field.append(c)
                    }
                } else if c == 0x22 {
                    inQuotes = true
                } else if c == 0x2C {
                    fields.append(String(decoding: field, as: UTF8.self)); field.removeAll(keepingCapacity: true)
                } else if c == 0x0A {
                    fields.append(String(decoding: field, as: UTF8.self)); field.removeAll(keepingCapacity: true)
                    endRecord()
                } else if c != 0x0D {
                    field.append(c)
                }
                i += 1
            }
            if !field.isEmpty || !fields.isEmpty {
                fields.append(String(decoding: field, as: UTF8.self))
                endRecord()
            }
        }
        return out
    }

    /// "Dickens, Charles, 1812-1870; Leech, John [Illustrator]" → "Dickens, Charles"
    static func gutendexAuthor(_ raw: String) -> String {
        guard var first = raw.components(separatedBy: "; ").first?.trimmingCharacters(in: .whitespaces),
              !first.isEmpty else { return "" }
        if let bracket = first.range(of: " [") { first = String(first[..<bracket.lowerBound]) }
        // Drop a trailing life-dates component ("1812-1870", "-1870", "1812-", "active 1650", "BCE"…)
        if let comma = first.range(of: ", ", options: .backwards) {
            let last = first[comma.upperBound...]
            if last.contains(where: { $0.isNumber }) { first = String(first[..<comma.lowerBound]) }
        }
        return first
    }

    // Processed format, one book per line: id \t title \t author \t authorKey \t tagKey
    private static func writeProcessed(_ entries: [Entry], to url: URL) {
        var out = ""
        out.reserveCapacity(entries.count * 200)
        for e in entries {
            out += "\(e.id)\t\(clean(e.title))\t\(clean(e.author))\t\(clean(e.authorKey))\t\(clean(e.tagKey))\n"
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(out.utf8).write(to: url, options: .atomic)
    }

    private static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    private static func loadProcessed(from url: URL) -> Index? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        var idx = Index()
        idx.ids.reserveCapacity(65_000)
        idx.buffer.reserveCapacity(data.count)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var cols: [Range<Int>] = []
            cols.reserveCapacity(5)
            var colStart = 0
            for i in 0..<b.count {
                let c = b[i]
                if c == 0x09 {
                    cols.append(colStart..<i); colStart = i + 1
                } else if c == 0x0A {
                    cols.append(colStart..<i)
                    if cols.count == 5 {
                        func str(_ r: Range<Int>) -> String { String(decoding: UnsafeBufferPointer(rebasing: b[r]), as: UTF8.self) }
                        if let id = Int32(str(cols[0])) {
                            let title = str(cols[1])
                            idx.append(id: id, title: title, author: str(cols[2]),
                                       titleKey: fold(title).utf8,
                                       authorKey: UnsafeBufferPointer(rebasing: b[cols[3]]),
                                       tagKey: UnsafeBufferPointer(rebasing: b[cols[4]]))
                        }
                    }
                    cols.removeAll(keepingCapacity: true)
                    colStart = i + 1
                }
            }
        }
        idx.finish()
        return idx
    }
}

// MARK: - Storage location

enum ExploreStorage {
    /// Application Support/Explore — not user-visible (unlike Documents) and
    /// not purged under storage pressure (unlike Caches).
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Explore", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}
