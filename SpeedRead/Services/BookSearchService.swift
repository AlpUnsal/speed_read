import Foundation
import UIKit

struct GutendexResponse: Codable {
    let count: Int
    let next: String?
    let previous: String?
    let results: [GutenbergBook]
}

struct GutenbergBook: Codable, Identifiable, Sendable {
    let id: Int
    let title: String
    let authors: [GutenbergAuthor]
    let formats: [String: String]
    let downloadCount: Int
    let subjects: [String]?
    let bookshelves: [String]?
    /// Derived once at creation — it runs a dozen regexes per tag, which was
    /// costing milliseconds per card on every SwiftUI re-render.
    let primaryGenre: String?

    enum CodingKeys: String, CodingKey {
        case id, title, authors, formats, subjects, bookshelves
        case downloadCount = "download_count"
    }

    init(id: Int, title: String, authors: [GutenbergAuthor], formats: [String: String],
         downloadCount: Int, subjects: [String]?, bookshelves: [String]?) {
        self.id = id
        self.title = title
        self.authors = authors
        self.formats = formats
        self.downloadCount = downloadCount
        self.subjects = subjects
        self.bookshelves = bookshelves
        self.primaryGenre = Self.computeGenre(subjects: subjects, bookshelves: bookshelves)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(Int.self, forKey: .id),
            title: try c.decode(String.self, forKey: .title),
            authors: try c.decode([GutenbergAuthor].self, forKey: .authors),
            formats: try c.decode([String: String].self, forKey: .formats),
            downloadCount: try c.decodeIfPresent(Int.self, forKey: .downloadCount) ?? 0,
            subjects: try c.decodeIfPresent([String].self, forKey: .subjects),
            bookshelves: try c.decodeIfPresent([String].self, forKey: .bookshelves)
        )
    }

    private func sanitize(urlString: String) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        var secureString = trimmed.replacingOccurrences(of: "http://", with: "https://")

        if secureString.hasPrefix("//") {
            secureString = "https:" + secureString
        } else if secureString.hasPrefix("/") {
            secureString = "https://www.gutenberg.org" + secureString
        } else if !secureString.hasPrefix("https://") {
            secureString = "https://" + secureString
        }

        if let url = URL(string: secureString) {
            return url
        }
        if let encoded = secureString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            return URL(string: encoded)
        }
        return nil
    }

    var epubURL: URL? {
        if let urlString = formats["application/epub+zip"] {
            return sanitize(urlString: urlString)
        }
        return nil
    }

    var txtURL: URL? {
        if let urlString = formats["text/plain; charset=us-ascii"] ?? formats["text/plain"] ?? formats["text/plain; charset=utf-8"] {
            return sanitize(urlString: urlString)
        }
        return nil
    }

    var bestDownloadURL: URL? {
        epubURL ?? txtURL
    }

    var coverURL: URL? {
        if let urlString = formats["image/jpeg"] {
            return sanitize(urlString: urlString)
        }
        return nil
    }

    var primaryAuthorName: String {
        guard let author = authors.first else { return "Unknown Author" }
        // Gutenberg authors are often "Last, First" -> Reverse it to "First Last"
        let parts = author.name.components(separatedBy: ", ")
        if parts.count == 2 {
            return "\(parts[1]) \(parts[0])"
        }
        return author.name
    }

    private static let preferredGenres: [(name: String, regex: NSRegularExpression)] = [
        "Sci-Fi", "Science Fiction", "Fantasy", "Mystery", "Romance", "Philosophy",
        "History", "Horror", "Thriller", "Adventure", "Poetry", "Drama",
    ].compactMap { name in
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: name))\\b"
        return (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)).map { (name, $0) }
    }

    private static func computeGenre(subjects: [String]?, bookshelves: [String]?) -> String? {
        let allTags = (subjects ?? []) + (bookshelves ?? [])
        if allTags.isEmpty { return nil }

        // 1. Check for strict whole-word matches in our preferred list
        for tag in allTags {
            let range = NSRange(tag.startIndex..., in: tag)
            for preferred in preferredGenres where preferred.regex.firstMatch(in: tag, range: range) != nil {
                return preferred.name == "Science Fiction" ? "Sci-Fi" : preferred.name
            }
        }

        // 2. If no preferred match, try to find a short, clean tag (e.g. "Science fiction")
        let cleanTags = allTags.compactMap { tag -> String? in
            // Remove Gutenberg specific classifications like "PS" or "PR"
            if tag.count <= 3 && tag.uppercased() == tag { return nil }

            // Exclude overly broad overarching categories
            if tag.lowercased().contains("category:") { return nil }

            // Extract before hyphens (e.g., "Science fiction -- History" -> "Science fiction")
            let baseTag = tag.components(separatedBy: " -- ").first ?? tag
            return baseTag.trimmingCharacters(in: .whitespaces)
        }

        return cleanTags.min(by: { $0.count < $1.count })
    }
}

struct GutenbergAuthor: Codable, Sendable {
    let name: String
    let birthYear: Int?
    let deathYear: Int?

    enum CodingKeys: String, CodingKey {
        case name
        case birthYear = "birth_year"
        case deathYear = "death_year"
    }
}

/// Explore's data source.
///
/// Measured on the simulator, the slow part is Gutendex itself, not the app:
/// only the Cloudflare-cached `sort=popular` page answers quickly (~0.1–0.4 s);
/// topic and search queries take 50–200 s or fail with 503/524. So:
/// - Genre rows are stale-while-revalidate: shown instantly from disk (or the
///   bundled seed on first launch) and refreshed quietly in the background.
/// - Search runs locally against `GutenbergCatalog` on every keystroke, with
///   Gutendex only as a fallback until the catalog has been downloaded.
@MainActor
final class BookSearchService: ObservableObject {
    static let genres = ["Fantasy", "Mystery", "Romance", "Philosophy", "History", "Horror"]

    @Published private(set) var genreBooks: [String: [GutenbergBook]] = [:]
    /// Genres with nothing to show because every fetch failed.
    @Published private(set) var failedGenres: Set<String> = []
    @Published private(set) var searchResults: [GutenbergBook] = []
    /// True only while the current query has no results to show yet.
    @Published private(set) var isSearching = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isCatalogReady = false

    private var query = ""
    private var searchTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var catalogTask: Task<Void, Never>?
    private var didLoadStored = false
    private var lastRefreshAttempt: [String: Date] = [:]
    private var fetchedAt: [String: Date] = [:]
    /// Gutendex download counts for every book we've seen — ranks local search.
    private var popularity: [Int: Int] = [:]

    private var fallbackCache: [String: [GutenbergBook]] = [:]
    private var fallbackCacheOrder: [String] = []

    private static let staleAfter: TimeInterval = 3 * 24 * 3600
    private static let retryGap: TimeInterval = 10 * 60

    /// Honors Cloudflare's `max-age=14400` so repeat requests skip the origin.
    private static let gutendex: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 30 << 20)
        config.requestCachePolicy = .useProtocolCachePolicy
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    private var memoryWarningObserver: NSObjectProtocol?

    init() {
        Task { await loadStoredLists() }
        // The search index is ~20 MB; give it back under memory pressure.
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.catalogTask?.cancel()
                self.catalogTask = nil
                self.isCatalogReady = false
                await GutenbergCatalog.shared.purge()
            }
        }
    }

    deinit {
        if let memoryWarningObserver { NotificationCenter.default.removeObserver(memoryWarningObserver) }
    }

    // MARK: - Lifecycle

    /// Call when Explore appears: shows cached lists, refreshes stale ones in
    /// the background and makes sure the search catalog is downloaded (but
    /// not loaded — browsing shouldn't pay for the search index).
    func onAppear() {
        Task {
            await loadStoredLists()
            refreshStaleLists()
        }
        Task.detached(priority: .utility) { _ = await GutenbergCatalog.shared.ensureDownloaded() }
    }

    /// Loads the search index; call when the search field gains focus.
    func prepareCatalog() {
        guard !isCatalogReady, catalogTask == nil else { return }
        catalogTask = Task { [weak self] in
            let ok = await GutenbergCatalog.shared.prepare()
            // Cancelled by a memory warning that purged the index meanwhile.
            guard let self, !Task.isCancelled else { return }
            self.catalogTask = nil
            guard ok else { return }
            self.isCatalogReady = true
            // A query typed while the catalog was loading reruns locally.
            if !self.query.isEmpty { self.runSearch(self.query, debounce: .zero) }
        }
    }

    func retry(genre: String) {
        lastRefreshAttempt[genre] = nil
        failedGenres.remove(genre)
        refreshTask?.cancel()
        refreshTask = nil
        refreshStaleLists(force: [genre])
    }

    func clearSearch() {
        setQuery("")
    }

    // MARK: - Stored lists

    private struct StoredList: Codable {
        let fetchedAt: Date
        let books: [GutenbergBook]
    }

    nonisolated private static func listURL(_ key: String) -> URL {
        let slug = key.isEmpty ? "popular" : key.lowercased()
        return ExploreStorage.directory.appendingPathComponent("list_\(slug).json")
    }

    /// Lists written by earlier versions, in Documents.
    nonisolated private static func legacyURL(_ key: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(key.isEmpty ? "gutendex_cache.json" : "genre_cache_\(key.lowercased()).json")
    }

    private func loadStoredLists() async {
        guard !didLoadStored else { return }
        didLoadStored = true
        let keys = [""] + Self.genres
        let loaded = await Task.detached(priority: .userInitiated) { () -> [String: StoredList] in
            let decoder = JSONDecoder()
            var out: [String: StoredList] = [:]
            var seed: [String: [GutenbergBook]]?
            for key in keys {
                if let data = try? Data(contentsOf: Self.listURL(key)),
                   let list = try? decoder.decode(StoredList.self, from: data) {
                    out[key] = list
                    continue
                }
                let legacy = Self.legacyURL(key)
                if let data = try? Data(contentsOf: legacy),
                   let books = (try? decoder.decode([GutenbergBook].self, from: data))
                    ?? (try? decoder.decode(GutendexResponse.self, from: data))?.results,
                   !books.isEmpty {
                    let stamp = UserDefaults.standard.object(forKey: "last_fetch_date_\(key)") as? Date ?? .distantPast
                    out[key] = StoredList(fetchedAt: stamp, books: books)
                    Self.write(out[key]!, key: key)
                    try? FileManager.default.removeItem(at: legacy)
                    continue
                }
                // First launch: the bundled snapshot, marked stale so it refreshes.
                if seed == nil {
                    seed = Bundle.main.url(forResource: "explore_seed", withExtension: "json")
                        .flatMap { try? Data(contentsOf: $0) }
                        .flatMap { try? decoder.decode([String: [GutenbergBook]].self, from: $0) } ?? [:]
                }
                if let books = seed?[key], !books.isEmpty {
                    out[key] = StoredList(fetchedAt: .distantPast, books: books)
                }
            }
            return out
        }.value

        var lists = genreBooks
        for (key, list) in loaded {
            fetchedAt[key] = list.fetchedAt
            notePopularity(list.books)
            if !key.isEmpty && lists[key] == nil { lists[key] = list.books }
        }
        genreBooks = lists
    }

    nonisolated private static func write(_ list: StoredList, key: String) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: listURL(key), options: .atomic)
    }

    private func notePopularity(_ books: [GutenbergBook]) {
        for b in books where b.downloadCount > 0 { popularity[b.id] = b.downloadCount }
    }

    // MARK: - Background refresh

    private func refreshStaleLists(force: Set<String> = []) {
        guard refreshTask == nil else { return }
        let now = Date()
        let due = ([""] + Self.genres).filter { key in
            if force.contains(key) { return true }
            if let tried = lastRefreshAttempt[key], now.timeIntervalSince(tried) < Self.retryGap { return false }
            return now.timeIntervalSince(fetchedAt[key] ?? .distantPast) > Self.staleAfter
        }
        guard !due.isEmpty else { return }
        for key in due { lastRefreshAttempt[key] = now }

        refreshTask = Task { [weak self] in
            // 1. The most-popular pages are what Cloudflare has cached
            //    (~0.2 s each, vs. 50–200 s for an uncached topic query).
            //    Gutendex sorts topic results by popularity too, so filtering
            //    these pages yields the same leading books per genre.
            let popular = await Self.fetchPopularPages()
            guard let self, !Task.isCancelled else { return }
            if !popular.isEmpty { self.apply(popular.map(Self.slim), for: "") }

            // 2. Genres the popular pages cover well are updated right away.
            let minimumRow = 12
            var short: [(genre: String, books: [GutenbergBook])] = []
            for genre in due where !genre.isEmpty {
                let books = Array(Self.filter(popular, forGenre: genre).prefix(Self.rowLength))
                if books.count >= minimumRow {
                    self.apply(self.merged(books, into: genre), for: genre)
                } else {
                    short.append((genre, books))
                }
            }

            // 3. The rest fall back to a topic query — one at a time, since
            //    parallel requests just queue behind each other at the slow
            //    origin — and never replace a fuller stored row.
            var failures = 0
            for (genre, derived) in short {
                guard !Task.isCancelled else { break }
                var books = derived
                if failures < 2 {
                    if let topical = await Self.fetchTopic(genre) {
                        failures = 0
                        let seen = Set(books.map(\.id))
                        books += topical.filter { !seen.contains($0.id) }
                        books = Array(books.prefix(Self.rowLength))
                    } else {
                        failures += 1
                    }
                }
                guard !Task.isCancelled else { break }
                let current = self.genreBooks[genre] ?? []
                if !books.isEmpty && books.count >= min(minimumRow, current.count) {
                    self.apply(self.merged(books, into: genre), for: genre)
                } else if current.isEmpty {
                    self.failedGenres.insert(genre)
                }
            }
            // A cancelled run was already replaced by `retry(genre:)`.
            if !Task.isCancelled { self.refreshTask = nil }
        }
    }

    nonisolated private static let rowLength = 32
    nonisolated private static let popularPages = 14

    /// Fresh books first, topped up with the stored row so a partial
    /// refresh (some pages timed out) never shrinks what's on screen.
    private func merged(_ fresh: [GutenbergBook], into genre: String) -> [GutenbergBook] {
        let seen = Set(fresh.map(\.id))
        let rest = (genreBooks[genre] ?? []).filter { !seen.contains($0.id) }
        return Array((fresh + rest).prefix(Self.rowLength))
    }

    private func apply(_ books: [GutenbergBook], for key: String) {
        notePopularity(books)
        guard !books.isEmpty else { return }
        fetchedAt[key] = Date()
        if !key.isEmpty {
            genreBooks[key] = books
            failedGenres.remove(key)
        }
        let list = StoredList(fetchedAt: Date(), books: books)
        Task.detached(priority: .utility) { Self.write(list, key: key) }
    }

    /// The popular list only feeds search ranking, so drop the bulky fields.
    nonisolated private static func slim(_ b: GutenbergBook) -> GutenbergBook {
        GutenbergBook(id: b.id, title: b.title, authors: b.authors, formats: [:],
                      downloadCount: b.downloadCount, subjects: nil, bookshelves: nil)
    }

    /// Pages 1…n of `sort=popular`, in order; pages that time out are skipped.
    nonisolated private static func fetchPopularPages() async -> [GutenbergBook] {
        await withTaskGroup(of: (Int, [GutenbergBook]).self) { group in
            for page in 1...popularPages {
                group.addTask {
                    var components = URLComponents(string: "https://gutendex.com/books/")!
                    components.queryItems = [
                        URLQueryItem(name: "languages", value: "en"),
                        URLQueryItem(name: "sort", value: "popular"),
                    ]
                    if page > 1 { components.queryItems?.append(URLQueryItem(name: "page", value: String(page))) }
                    let books = (try? await gutendexRequest(components, timeout: 6))?.results ?? []
                    return (page, books)
                }
            }
            var pages: [Int: [GutenbergBook]] = [:]
            for await (page, books) in group { pages[page] = books }
            var seen = Set<Int>()
            return (1...popularPages).flatMap { pages[$0] ?? [] }.filter { seen.insert($0.id).inserted }
        }
    }

    nonisolated private static func fetchTopic(_ topic: String) async -> [GutenbergBook]? {
        var components = URLComponents(string: "https://gutendex.com/books/")!
        let apiTopic = topic.lowercased() == "sci-fi" ? "science fiction" : topic
        components.queryItems = [
            URLQueryItem(name: "languages", value: "en"),
            URLQueryItem(name: "topic", value: apiTopic),
        ]
        // Background work: wait out the slow origin, but give up before
        // Cloudflare's own ~100 s 524 timeout.
        guard let response = try? await gutendexRequest(components, timeout: 95) else { return nil }
        return filter(response.results, forGenre: topic)
    }

    nonisolated private static func gutendexRequest(_ components: URLComponents, timeout: TimeInterval) async throws -> GutendexResponse {
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let (data, response) = try await gutendex.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(GutendexResponse.self, from: data)
    }

    /// Gutendex's topic match is broad; keep books that really are the genre.
    nonisolated static func filter(_ books: [GutenbergBook], forGenre topic: String) -> [GutenbergBook] {
        let isSciFi = topic.lowercased() == "sci-fi"
        let targetGenre = isSciFi ? "science fiction" : topic.lowercased()

        // Exclusions prevent genre bleed (e.g. Frankenstein showing up in Sci-Fi as Horror)
        let exclusions: [String: [String]] = [
            "sci-fi": ["horror", "fantasy", "gothic", "vampire", "magic", "monster"],
            "science fiction": ["horror", "fantasy", "gothic", "vampire", "magic", "monster"],
            "fantasy": ["horror", "science fiction", "sci-fi", "gothic", "vampire", "space", "alien"],
            "mystery": ["horror", "fantasy", "science fiction", "sci-fi", "romance"],
            "romance": ["horror", "science fiction", "sci-fi"],
            "horror": ["romance"],
            "philosophy": ["fantasy", "science fiction", "sci-fi", "horror", "romance"],
            "history": ["fantasy", "science fiction", "sci-fi", "horror", "romance"],
        ]
        let exclusionRegexes = (exclusions[topic.lowercased()] ?? []).compactMap {
            try? NSRegularExpression(pattern: "\\b\($0)\\b", options: .caseInsensitive)
        }

        return books.filter { book in
            let allTags = (book.subjects ?? []) + (book.bookshelves ?? [])
            let hasExclusion = allTags.contains { tag in
                let range = NSRange(tag.startIndex..., in: tag)
                return exclusionRegexes.contains { $0.firstMatch(in: tag, range: range) != nil }
            }
            if hasExclusion { return false }

            return allTags.contains { tag in
                let lowerTag = tag.lowercased()
                // Ignore Gutendex's overarching, inaccurate groupings
                if lowerTag.contains("category: science-fiction & fantasy") { return false }
                if isSciFi {
                    return lowerTag.contains(targetGenre) || lowerTag.contains("sci-fi") || lowerTag.contains("sci fi")
                }
                return lowerTag.contains(targetGenre)
            }
        }
    }

    // MARK: - Search

    /// Call on every keystroke. Debounces, cancels the previous search and
    /// never lets a stale response overwrite a newer query's results.
    func setQuery(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != query else { return }
        query = trimmed
        searchTask?.cancel()
        errorMessage = nil

        if trimmed.isEmpty {
            searchResults = []
            isSearching = false
            return
        }
        prepareCatalog()
        // Local search is ~10 ms, so only coalesce bursts of typing; the
        // network fallback waits for a pause so it doesn't spam the origin.
        runSearch(trimmed, debounce: isCatalogReady ? .milliseconds(60) : .milliseconds(450))
    }

    func retrySearch() {
        let q = query
        query = ""
        setQuery(q)
    }

    private func runSearch(_ q: String, debounce: Duration) {
        searchTask?.cancel()
        // Keep the previous results on screen while typing; a spinner only
        // when there's nothing to show yet.
        if searchResults.isEmpty { isSearching = true }

        searchTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard let self, !Task.isCancelled else { return }

            if self.isCatalogReady {
                let books = await GutenbergCatalog.shared.search(q, popularity: self.popularity)
                guard !Task.isCancelled, q == self.query else { return }
                self.searchResults = books
                self.isSearching = false
                return
            }

            if let cached = self.fallbackCache[q.lowercased()] {
                self.searchResults = cached
                self.isSearching = false
                return
            }

            self.isSearching = true
            do {
                var components = URLComponents(string: "https://gutendex.com/books/")!
                components.queryItems = [
                    URLQueryItem(name: "languages", value: "en"),
                    URLQueryItem(name: "search", value: q),
                ]
                let response = try await Self.gutendexRequest(components, timeout: 20)
                guard !Task.isCancelled, q == self.query else { return }
                self.notePopularity(response.results)
                self.rememberFallback(response.results, for: q.lowercased())
                self.searchResults = response.results
                self.isSearching = false
            } catch {
                guard !Task.isCancelled, q == self.query else { return }
                // If the catalog finished meanwhile, prepareCatalog reruns the query.
                guard !self.isCatalogReady else { return }
                self.isSearching = false
                self.searchResults = []
                self.errorMessage = "Search is slow right now. Try again in a moment."
            }
        }
    }

    private func rememberFallback(_ books: [GutenbergBook], for key: String) {
        if fallbackCacheOrder.count >= 20 {
            fallbackCache.removeValue(forKey: fallbackCacheOrder.removeFirst())
        }
        fallbackCache[key] = books
        fallbackCacheOrder.removeAll { $0 == key }
        fallbackCacheOrder.append(key)
    }
}
