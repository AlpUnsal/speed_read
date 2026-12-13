import SwiftUI

/// Search sheet. Matches are grouped under the book's contents (the same
/// rows as the chapter list, with match counts where the minutes were),
/// opened at the reader's chapter with the reading position marked between
/// the match just passed and the ones ahead. Before anything is typed it
/// shows this book's recent searches.
struct WordSearchView: View {
    @ObservedObject var viewModel: RSVPViewModel
    @Binding var isPresented: Bool
    var documentId: UUID? = nil
    var bookTitle: String? = nil

    @ObservedObject private var settings = SettingsManager.shared
    @StateObject private var search = BookSearchModel()
    @State private var query = ""
    @State private var recents: [String] = []
    /// Chapters opened up to show their matches.
    @State private var expanded: Set<UUID> = []
    /// Chapters showing every match rather than the first few.
    @State private var showingAll: Set<UUID> = []
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                recentsList
            } else {
                results
            }
        }
        .background(settings.backgroundColor.ignoresSafeArea())
        .onAppear {
            recents = SearchRecents.load(for: documentId)
            search.prepare(words: viewModel.words, cacheKey: "\(documentId?.uuidString ?? "sample")-\(viewModel.words.count)")
            // Let the sheet finish growing before the keyboard rises.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { fieldFocused = true }
        }
        .onChange(of: query) { _, newValue in
            search.update(query: newValue)
        }
        .onChange(of: search.generation) { _, _ in
            showingAll = []
            var open: Set<UUID> = currentLeaf.map { [$0.id] } ?? []
            // A handful of matches: show them all without a tap.
            if search.matches.count <= 8 {
                for leaf in leaves where !leaf.matchRange.isEmpty { open.insert(leaf.id) }
            }
            expanded = open
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .light))
                    .foregroundColor(settings.secondaryTextColor)
                TextField("", text: $query, prompt: Text(placeholder).foregroundColor(settings.mutedTextColor))
                    .font(.custom("EBGaramond-Regular", size: 19))
                    .foregroundColor(settings.textColor)
                    .tint(settings.accentColor)
                    .focused($fieldFocused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onSubmit { remember(query) }
                if !query.isEmpty {
                    Button(action: { query = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundColor(settings.mutedTextColor)
                            .frame(width: 36, height: 44)
                            .contentShape(Rectangle())
                    }
                    .padding(.trailing, -10)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(Capsule().fill(settings.cardBackgroundColor))

            Button(action: { isPresented = false }) {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .light))
                    .foregroundColor(settings.textColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .glassBackground(in: Circle(), legacyMaterial: false)
            }
            .buttonStyle(ScaleButtonStyle())
            .accessibilityLabel("Close search")
        }
        .padding(.horizontal, 16)
        .padding(.top, 22)
        .padding(.bottom, 8)
    }

    private var placeholder: String {
        if let bookTitle, !bookTitle.isEmpty { return "Search \(bookTitle)" }
        return "Search this book"
    }

    // MARK: - Recents

    @ViewBuilder
    private var recentsList: some View {
        if recents.isEmpty {
            Spacer()
        } else {
            List {
                Section {
                    ForEach(recents, id: \.self) { recent in
                        Button(action: { query = recent }) {
                            HStack(spacing: 14) {
                                Image(systemName: "clock")
                                    .font(.system(size: 15, weight: .light))
                                    .foregroundColor(settings.mutedTextColor)
                                Text(recent)
                                    .font(.custom("EBGaramond-Regular", size: 18))
                                    .foregroundColor(upcomingTextColor)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                withAnimation { recents = SearchRecents.remove(recent, for: documentId) }
                            } label: {
                                Text("Remove")
                            }
                            .tint(settings.accentColor)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 24))
                    }
                } header: {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Recent")
                            .font(.custom("EBGaramond-Regular", size: 15).smallCaps())
                            .tracking(0.9)
                            .foregroundColor(settings.secondaryTextColor)
                        Spacer()
                        Button(action: {
                            withAnimation { recents = SearchRecents.clear(for: documentId) }
                        }) {
                            Text("Clear")
                                .font(.custom("EBGaramond-Regular", size: 16))
                                .foregroundColor(settings.secondaryTextColor)
                                .padding(.vertical, 6)
                                .padding(.leading, 12)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                        .accessibilityLabel("Clear recent searches")
                    }
                    .textCase(nil)
                    .padding(.horizontal, 8)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 44)
        }
    }

    // MARK: - Results

    @ViewBuilder
    private var results: some View {
        if search.matches.isEmpty {
            Spacer()
            if search.hasResult(for: query) {
                Text("No matches")
                    .font(.custom("EBGaramond-Regular", size: 17))
                    .foregroundColor(settings.secondaryTextColor)
            }
            Spacer()
            Spacer()
        } else {
            let layout = resultLayout
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        Text(summary)
                            .font(.custom("EBGaramond-Regular", size: 14))
                            .foregroundColor(settings.secondaryTextColor)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 2)
                            .padding(.bottom, 6)
                        ForEach(layout.items) { item in
                            row(for: item, showsNumerals: layout.showsNumerals)
                                .id(item.id)
                        }
                    }
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.immediately)
                .onAppear { scrollToReader(proxy, layout) }
                .onChange(of: search.generation) { _, _ in
                    // The expansion state updates in the same pass; scroll after it.
                    DispatchQueue.main.async { scrollToReader(proxy, resultLayout) }
                }
            }
        }
    }

    private func scrollToReader(_ proxy: ScrollViewProxy, _ layout: ResultLayout) {
        guard let target = layout.anchorID else { return }
        proxy.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.15))
    }

    private var summary: String {
        let total = search.matches.count
        let ahead = total - lowerBound(search.matches, viewModel.currentIndex + 1)
        let count = total == 1 ? "1 match" : "\(total.formatted()) matches"
        return ahead == total ? count : "\(count) · \(ahead.formatted()) ahead of you"
    }

    @ViewBuilder
    private func row(for item: ResultItem, showsNumerals: Bool) -> some View {
        switch item.kind {
        case .group(let entry):
            ContentsGroupHeader(entry: entry) {}
        case .chapter(let entry, let marksPosition, let chapterID):
            ContentsRow(entry: entry, showsNumeralColumn: showsNumerals, marksPosition: marksPosition) {
                withAnimation(.easeInOut(duration: 0.25)) {
                    if expanded.contains(chapterID) {
                        expanded.remove(chapterID)
                    } else {
                        expanded.insert(chapterID)
                    }
                }
            }
        case .match(let wordIndex, let isBehind, let fill, let dot):
            SearchMatchRow(
                snippet: snippet(at: wordIndex),
                isBehind: isBehind,
                spineFill: fill,
                marksPosition: dot,
                leadingInset: showsNumerals ? 74 : 36
            ) {
                open(wordIndex)
            }
        case .more(let chapterID, let count, let fill):
            Button(action: {
                withAnimation(.easeInOut(duration: 0.25)) { _ = showingAll.insert(chapterID) }
            }) {
                Text("All \(count.formatted()) in this chapter")
                    .font(.custom("EBGaramond-Regular", size: 15))
                    .foregroundColor(settings.secondaryTextColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, showsNumerals ? 74 : 36)
                    .padding(.trailing, 24)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                    .background(alignment: .leading) {
                        ContentsSpine(fill: fill).padding(.leading, ContentsRow.spineInset)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
        }
    }

    // MARK: - Actions

    private func open(_ wordIndex: Int) {
        remember(query)
        viewModel.goToIndex(wordIndex)
        isPresented = false
    }

    private func remember(_ text: String) {
        recents = SearchRecents.add(text, for: documentId)
    }

    // MARK: - Snippets

    private func snippet(at index: Int) -> SearchSnippet {
        let words = viewModel.words
        guard words.indices.contains(index) else { return SearchSnippet(before: "", match: "", after: "") }
        let showMarkers = settings.showCitationMarkers
        func shown(_ range: Range<Int>) -> [String] {
            range.clamped(to: words.indices).map { RaisedText.displayed(words[$0], showMarkers: showMarkers) }
        }
        let length = max(1, search.termCount)
        var before = shown((index - 5)..<index)
        // Keep the match on screen: a long lead-in loses its first words.
        while before.count > 1, before.joined(separator: " ").count > 30 { before.removeFirst() }
        let match = shown(index..<(index + length))
        let after = shown((index + length)..<(index + length + 8))
        return SearchSnippet(
            before: before.isEmpty ? "" : before.joined(separator: " ") + " ",
            match: match.joined(separator: " "),
            after: after.isEmpty ? "" : " " + after.joined(separator: " ")
        )
    }

    // MARK: - Layout

    private struct Leaf {
        let index: Int          // into navigationPoints
        let point: NavigationPoint
        let start: Int
        let end: Int
        let matchRange: Range<Int>   // into matches
        var id: UUID { point.id }
    }

    /// Chapters (contents entries that aren't group headings or word-count
    /// pages), each owning the words up to the next one.
    private var leaves: [Leaf] {
        let points = viewModel.navigationPoints
        let matches = search.matches
        let candidates = points.indices.filter { i in
            points[i].type != .page && !isGroupHeader(at: i)
        }
        guard candidates.count >= 2 else { return [] }
        let total = max(viewModel.words.count, 1)
        return candidates.enumerated().map { n, i in
            // The first chapter also owns anything before it.
            let start = n == 0 ? 0 : points[i].wordStartIndex
            let end = n + 1 < candidates.count ? points[candidates[n + 1]].wordStartIndex : total
            let lo = lowerBound(matches, start)
            let hi = max(lo, lowerBound(matches, end))
            return Leaf(index: i, point: points[i], start: start, end: end, matchRange: lo..<hi)
        }
    }

    private var currentLeaf: Leaf? {
        let position = viewModel.currentIndex
        return leaves.last { $0.start <= position } ?? leaves.first
    }

    private func isGroupHeader(at index: Int) -> Bool {
        let points = viewModel.navigationPoints
        guard index + 1 < points.count else { return false }
        return (points[index + 1].level ?? 1) > (points[index].level ?? 1)
    }

    private struct ResultLayout {
        var items: [ResultItem] = []
        var showsNumerals = false
        var anchorID: String?
    }

    private var resultLayout: ResultLayout {
        let matches = search.matches
        let position = viewModel.currentIndex
        let leaves = self.leaves
        var layout = ResultLayout()

        // No real chapters: one list of every match, marked at the reader.
        guard !leaves.isEmpty else {
            let ahead = lowerBound(matches, position + 1)
            for (k, w) in matches.enumerated() {
                let behind = k < ahead
                let dotTop = k == ahead
                let dotBottom = ahead == matches.count && k == matches.count - 1
                layout.items.append(ResultItem(id: "m\(w)", kind: .match(w, isBehind: behind, fill: behind ? 1 : 0, dot: dotTop || dotBottom)))
            }
            layout.anchorID = matches.indices.contains(max(0, ahead - 1)) ? "m\(matches[max(0, ahead - 1)])" : nil
            return layout
        }

        let points = viewModel.navigationPoints
        let current = currentLeaf
        let baseLevel = leaves.map { $0.point.level ?? 1 }.min() ?? 1
        var pendingGroups: [Int] = []
        var groupCursor = 0

        for leaf in leaves {
            let count = leaf.matchRange.count
            let isCurrent = leaf.id == current?.id
            // Group headings that come before this chapter.
            while groupCursor < leaf.index {
                if isGroupHeader(at: groupCursor), points[groupCursor].type != .page {
                    let level = points[groupCursor].level ?? 1
                    pendingGroups.removeAll { (points[$0].level ?? 1) >= level }
                    pendingGroups.append(groupCursor)
                }
                groupCursor += 1
            }
            groupCursor = leaf.index + 1
            guard count > 0 || isCurrent else { continue }

            for g in pendingGroups {
                let group = points[g]
                let entry = ContentsEntry(
                    point: group, isGroupHeader: true, numeral: nil, name: group.title, indent: 0,
                    state: group.wordStartIndex <= position ? .read : .upcoming,
                    spineFill: group.wordStartIndex <= position ? 1 : 0, duration: "")
                layout.items.append(ResultItem(id: "g\(group.id)", kind: .group(entry)))
            }
            pendingGroups.removeAll()

            let split = ContentsFormatting.split(leaf.point.title)
            if split.numeral != nil { layout.showsNumerals = true }
            let state: ContentsRowState = isCurrent ? .current : (leaf.end <= position ? .read : .upcoming)
            let open = expanded.contains(leaf.id) && count > 0
            let rowFill: Double
            switch state {
            case .read: rowFill = 1
            case .upcoming: rowFill = 0
            case .current: rowFill = open ? 1 : leaf.point.progress(at: position)
            }
            let entry = ContentsEntry(
                point: leaf.point, isGroupHeader: false, numeral: split.numeral, name: split.name,
                indent: CGFloat(min(max(0, (leaf.point.level ?? 1) - baseLevel), 3)) * 14,
                state: state, spineFill: rowFill, duration: count.formatted())
            let rowID = "c\(leaf.id)"
            layout.items.append(ResultItem(id: rowID, kind: .chapter(entry, marksPosition: isCurrent && !open, chapterID: leaf.id)))
            if isCurrent { layout.anchorID = rowID }
            guard open else { continue }

            // Which of this chapter's matches to show.
            let all = leaf.matchRange
            let firstAhead = isCurrent ? lowerBound(matches, position + 1) : all.lowerBound
            var shown: Range<Int>
            if showingAll.contains(leaf.id) {
                shown = all
            } else if isCurrent {
                if firstAhead < all.upperBound {
                    let start = max(all.lowerBound, firstAhead - 1)
                    shown = start..<min(all.upperBound, firstAhead + 3)
                } else {
                    shown = max(all.lowerBound, all.upperBound - 4)..<all.upperBound
                }
            } else {
                shown = all.lowerBound..<min(all.upperBound, all.lowerBound + 3)
            }
            for k in shown {
                let behind: Bool
                switch state {
                case .read: behind = true
                case .upcoming: behind = false
                case .current: behind = k < firstAhead
                }
                let dotTop = isCurrent && k == firstAhead
                // Every match in the chapter is behind: mark after the last one.
                let dotBottom = isCurrent && firstAhead >= all.upperBound && k == all.upperBound - 1
                layout.items.append(ResultItem(
                    id: "m\(matches[k])",
                    kind: .match(matches[k], isBehind: behind, fill: (behind && !dotTop) || dotBottom ? 1 : 0, dot: dotTop || dotBottom)))
            }
            if shown.count < count {
                let fill: Double = state == .read ? 1 : 0
                layout.items.append(ResultItem(id: "more\(leaf.id)", kind: .more(leaf.id, count: count, fill: fill)))
            }
        }
        return layout
    }

    /// First position in sorted `values` whose value is ≥ `target`.
    private func lowerBound(_ values: [Int], _ target: Int) -> Int {
        var lo = 0, hi = values.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if values[mid] < target { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private var upcomingTextColor: Color {
        switch settings.theme {
        case .black, .grey: return Color(hex: "AAAAAA")
        default: return Color(hex: "444444")
        }
    }
}

// MARK: - Items

private struct ResultItem: Identifiable {
    enum Kind {
        case group(ContentsEntry)
        case chapter(ContentsEntry, marksPosition: Bool, chapterID: UUID)
        case match(Int, isBehind: Bool, fill: Double, dot: Bool)
        case more(UUID, count: Int, fill: Double)
    }
    let id: String
    let kind: Kind
}

private struct SearchSnippet {
    let before: String
    let match: String
    let after: String
}

/// One match: a line of context with the matched words in the accent colour,
/// on the same spine as the contents rows.
private struct SearchMatchRow: View {
    let snippet: SearchSnippet
    let isBehind: Bool
    let spineFill: Double
    let marksPosition: Bool
    let leadingInset: CGFloat
    let onTap: () -> Void

    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        Button(action: onTap) {
            (Text(snippet.before)
                + Text(snippet.match).foregroundColor(isBehind ? settings.secondaryTextColor : settings.accentColor)
                + Text(snippet.after))
                .font(.custom("EBGaramond-Regular", size: 16))
                .foregroundColor(isBehind ? settings.mutedTextColor : contextColor)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, leadingInset)
                .padding(.trailing, 24)
                .padding(.vertical, 8)
                .background(alignment: .leading) {
                    ContentsSpine(fill: spineFill, marksPosition: marksPosition)
                        .padding(.leading, ContentsRow.spineInset)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityLabel(Text(snippet.before + snippet.match + snippet.after))
    }

    private var contextColor: Color {
        switch settings.theme {
        case .black, .grey: return Color(hex: "BBBBBB")
        default: return Color(hex: "444444")
        }
    }
}

// MARK: - Search model

/// Runs searches off the main thread, a beat after typing stops, and keeps
/// the latest matches. The per-book index is built once and reused.
@MainActor
final class BookSearchModel: ObservableObject {
    @Published private(set) var matches: [Int] = []
    /// Bumps whenever `matches` is replaced.
    @Published private(set) var generation = 0
    /// Number of words in the query the current matches belong to.
    private(set) var termCount = 1
    private var resultQuery: String?

    private var words: [String] = []
    private var cacheKey = ""
    private var engine: BookTextSearch?
    private var task: Task<Void, Never>?

    private static var cached: (key: String, engine: BookTextSearch)?

    func prepare(words: [String], cacheKey: String) {
        self.words = words
        self.cacheKey = cacheKey
        if let cached = Self.cached, cached.key == cacheKey { engine = cached.engine }
    }

    /// Whether the matches shown belong to `query` (so "No matches" is real).
    func hasResult(for query: String) -> Bool {
        resultQuery == BookTextSearch.terms(for: query).joined(separator: " ")
    }

    func update(query: String) {
        task?.cancel()
        let terms = BookTextSearch.terms(for: query)
        guard !terms.isEmpty else {
            matches = []
            resultQuery = nil
            generation += 1
            return
        }
        let words = self.words
        let existing = engine
        let key = cacheKey
        task = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let engine = existing ?? BookTextSearch(words: words)
            let found = engine.matches(for: terms) { Task.isCancelled }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.engine == nil {
                    self.engine = engine
                    Self.cached = (key, engine)
                }
                self.termCount = terms.count
                self.resultQuery = terms.joined(separator: " ")
                self.matches = found
                self.generation += 1
            }
        }
    }
}

// MARK: - Recent searches

/// A book's recent searches, newest first.
enum SearchRecents {
    private static let limit = 8

    private static func key(_ id: UUID?) -> String? {
        id.map { "searchRecents.\($0.uuidString)" }
    }

    static func load(for id: UUID?) -> [String] {
        guard let key = key(id) else { return [] }
        return UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    @discardableResult
    static func add(_ query: String, for id: UUID?) -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = load(for: id)
        guard let key = key(id), !q.isEmpty else { return list }
        list.removeAll { $0.compare(q, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        list.insert(q, at: 0)
        list = Array(list.prefix(limit))
        UserDefaults.standard.set(list, forKey: key)
        return list
    }

    static func remove(_ query: String, for id: UUID?) -> [String] {
        guard let key = key(id) else { return [] }
        let list = load(for: id).filter { $0 != query }
        UserDefaults.standard.set(list, forKey: key)
        return list
    }

    static func clear(for id: UUID?) -> [String] {
        if let key = key(id) { UserDefaults.standard.removeObject(forKey: key) }
        return []
    }
}
