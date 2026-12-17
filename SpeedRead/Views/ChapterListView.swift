import SwiftUI

/// Modal view showing all navigation points with progress
struct ChapterListView: View {
    enum Tab {
        case sections
        case figures
        case history
    }
    
    @ObservedObject var viewModel: RSVPViewModel
    @ObservedObject private var settings = SettingsManager.shared
    @Binding var isPresented: Bool
    /// Shown above the contents; nil hides it.
    var bookTitle: String? = nil

    @State private var selectedTab: Tab = .sections
    
    var body: some View {
        NavigationStack {
            ZStack {
                settings.backgroundColor
                    .ignoresSafeArea()
                
                VStack(spacing: 0) {
                    // Segmented Picker — only when there is more than Sections
                    // to choose from: Figures needs figures, History needs history.
                    if hasFigures || hasHistory {
                        Picker("View", selection: tabSelection) {
                            Text("Sections").tag(Tab.sections)
                            if hasFigures {
                                Text("Figures").tag(Tab.figures)
                            }
                            if hasHistory {
                                Text("History").tag(Tab.history)
                            }
                        }
                        .pickerStyle(SegmentedPickerStyle())
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(settings.backgroundColor)
                    }

                    if activeTab == .sections {
                        if viewModel.navigationPoints.isEmpty {
                            Spacer()
                            VStack(spacing: 12) {
                                Text("No chapters available")
                                    .font(.custom("EBGaramond-Regular", size: 16))
                                    .foregroundColor(secondaryTextColor)
                            }
                            Spacer()
                        } else {
                            let entries = contentsEntries
                            let showsNumerals = entries.contains { !$0.isGroupHeader && $0.numeral != nil }
                            ScrollViewReader { proxy in
                                ScrollView {
                                    LazyVStack(spacing: 0) {
                                        contentsHeader

                                        ForEach(entries) { entry in
                                            Group {
                                                if entry.isGroupHeader {
                                                    ContentsGroupHeader(entry: entry) { jump(to: entry.point) }
                                                } else {
                                                    ContentsRow(entry: entry, showsNumeralColumn: showsNumerals) { jump(to: entry.point) }
                                                }
                                            }
                                            .id(entry.id)
                                        }
                                    }
                                    .padding(.bottom, 24)
                                }
                                .onAppear {
                                    if let current = viewModel.currentNavigationPoint {
                                        proxy.scrollTo(current.id, anchor: .center)
                                    }
                                }
                            }
                        }
                    } else if activeTab == .figures {
                        // Figures Tab (only reachable when the document has figures)
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(viewModel.figureAnnotations.enumerated()), id: \.element.id) { index, figure in
                                    FigureRow(
                                        figure: figure,
                                        onTap: {
                                            viewModel.showKnownFigure(figure)
                                            isPresented = false
                                        }
                                    )
                                    
                                    if index < viewModel.figureAnnotations.count - 1 {
                                        Divider()
                                            .background(dividerColor)
                                    }
                                }
                            }
                            .padding(.vertical, 8)
                        }
                    } else {
                        // History Tab — recent positions the user can jump back to
                        if viewModel.positionHistory.isEmpty {
                            Spacer()
                            VStack(spacing: 12) {
                                Text("No history yet")
                                    .font(.custom("EBGaramond-Regular", size: 16))
                                    .foregroundColor(secondaryTextColor)
                            }
                            Spacer()
                        } else {
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach(Array(viewModel.positionHistory.enumerated()), id: \.element.id) { index, snapshot in
                                        HistoryRow(
                                            snapshot: snapshot,
                                            onTap: {
                                                viewModel.markDepartureForNextJump(viewModel.currentIndex)
                                                viewModel.goToIndex(snapshot.wordIndex)
                                                isPresented = false
                                            }
                                        )

                                        if index < viewModel.positionHistory.count - 1 {
                                            Divider()
                                                .background(dividerColor)
                                        }
                                    }
                                }
                                .padding(.vertical, 8)
                            }
                        }
                    }
                }
            }
            .navigationTitle(activeTab == .sections ? "Sections" : (activeTab == .figures ? "Figures" : "History"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SheetCloseButton { isPresented = false }
                }
            }
        }
    }

    // MARK: - Tabs

    private var hasFigures: Bool { !viewModel.figureAnnotations.isEmpty }
    private var hasHistory: Bool { !viewModel.positionHistory.isEmpty }

    /// The tab actually shown: a tab with nothing in it falls back to Sections.
    private var activeTab: Tab {
        switch selectedTab {
        case .figures where !hasFigures, .history where !hasHistory: return .sections
        default: return selectedTab
        }
    }

    /// Picker binding that never selects a hidden segment.
    private var tabSelection: Binding<Tab> {
        Binding(get: { activeTab }, set: { selectedTab = $0 })
    }

    // MARK: - Contents

    private func jump(to point: NavigationPoint) {
        viewModel.jumpToNavigationPoint(point)
        isPresented = false
    }

    /// Book title and what's left, at the reader's current speed.
    private var contentsHeader: some View {
        let remaining = max(0, viewModel.totalWords - viewModel.currentIndex)
        let summary = remaining <= 1
            ? "Book 100%"
            : "Book \(viewModel.bookProgressPercentage)% · \(ContentsFormatting.duration(words: remaining, wpm: viewModel.wordsPerMinute)) left"
        return VStack(spacing: 3) {
            if let bookTitle, !bookTitle.isEmpty {
                Text(bookTitle)
                    .font(.custom("EBGaramond-Regular", size: 22))
                    .foregroundColor(settings.textColor)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            Text(summary)
                .font(.custom("EBGaramond-Regular", size: 14))
                .foregroundColor(settings.secondaryTextColor)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private var contentsEntries: [ContentsEntry] {
        let points = viewModel.navigationPoints
        let current = viewModel.currentIndex
        let currentId = viewModel.currentNavigationPoint?.id
        let wpm = viewModel.wordsPerMinute
        let groups = points.indices.map { isGroupHeader(at: $0) }
        // Nesting under a group heading is shown by the heading itself;
        // only levels deeper than the shallowest entry get indented.
        let baseLevel = points.indices.filter { !groups[$0] }.map { points[$0].level ?? 1 }.min() ?? 1
        return points.indices.map { i in
            let point = points[i]
            let state: ContentsRowState = point.id == currentId
                ? .current
                : (current >= point.wordEndIndex ? .read : .upcoming)
            let fill: Double
            switch state {
            case .current: fill = groups[i] ? 1 : point.progress(at: current)
            case .read: fill = 1
            case .upcoming: fill = 0
            }
            let split = groups[i] ? (numeral: nil, name: point.title) : ContentsFormatting.split(point.title)
            return ContentsEntry(
                point: point,
                isGroupHeader: groups[i],
                numeral: split.numeral,
                name: split.name,
                indent: CGFloat(min(max(0, (point.level ?? 1) - baseLevel), 3)) * 14,
                state: state,
                spineFill: fill,
                duration: state == .current && !groups[i]
                    ? ContentsFormatting.duration(words: point.wordEndIndex - current, wpm: wpm) + " left"
                    : ContentsFormatting.duration(words: point.wordCount, wpm: wpm)
            )
        }
    }
    
    /// An entry whose next entry is nested deeper ("PART I" before its
    /// chapters) — shown as a section header rather than a readable chapter.
    private func isGroupHeader(at index: Int) -> Bool {
        let points = viewModel.navigationPoints
        guard index + 1 < points.count else { return false }
        return (points[index + 1].level ?? 1) > (points[index].level ?? 1)
    }

    // MARK: - Theme Colors
    
    private var mutedTextColor: Color {
        switch settings.theme {
        case .cream, .white: return Color(hex: "999999")
        default: return Color(hex: "555555")
        }
    }
    
    private var secondaryTextColor: Color {
        switch settings.theme {
        case .cream, .white: return Color(hex: "666666")
        default: return Color(hex: "888888")
        }
    }
    
    private var dividerColor: Color {
        switch settings.theme {
        case .cream: return Color(hex: "EAE8BD")
        case .white: return Color(hex: "E0E0E0")
        case .sage: return Color(hex: "A9D0B3")
        case .iceBlue: return Color(hex: "7AC0CD")
        case .cherry: return Color(hex: "E2908F")
        case .lilac: return Color(hex: "C69CC6")
        default: return Color(hex: "2A2A2A")
        }
    }
}

// MARK: - Contents (Sections tab)

/// How far the reader has got through one contents entry.
enum ContentsRowState {
    case read, current, upcoming
}

/// One precomputed contents entry: title split for the numeral column,
/// reading state and duration at the reader's current speed.
struct ContentsEntry: Identifiable {
    let point: NavigationPoint
    let isGroupHeader: Bool
    let numeral: String?
    let name: String
    let indent: CGFloat
    let state: ContentsRowState
    let spineFill: Double
    let duration: String

    var id: UUID { point.id }
}

/// Printed-book style layout helpers for the contents list.
enum ContentsFormatting {
    /// Splits a contents title into a leading numeral and the rest, for the
    /// numeral column: "CHAPTER IV. The Preparation" → ("IV", "The Preparation"),
    /// "3.1 Emergence of…" → ("3.1", "Emergence of…"). Titles without a
    /// recognisable numeral, or with nothing after it ("CHAPTER I."), come
    /// back whole.
    static func split(_ title: String) -> (numeral: String?, name: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = t as NSString
        let range = NSRange(location: 0, length: ns.length)
        for regex in numeralPatterns {
            guard let m = regex.firstMatch(in: t, range: range) else { continue }
            let numeral = ns.substring(with: m.range(at: 1))
            let rest = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? (nil, t) : (numeral, rest)
        }
        return (nil, t)
    }

    private static let numeralPatterns: [NSRegularExpression] = [
        // "CHAPTER IV. The Preparation", "Chapter 12: Home", "Part 2 — Exile"
        try! NSRegularExpression(pattern: "^(?i:chapter|chap\\.|ch\\.|part|book|letter|canto|section)\\s+([IVXLCDM]+|\\d{1,3})\\b[\\s.:\\-\u{2014}\u{2013}]*(.*)$"),
        // "3.1 Emergence of…", "12. Home"
        try! NSRegularExpression(pattern: "^(\\d{1,3}(?:\\.\\d{1,3})*)\\.?\\s+(\\S.*)$"),
        // "IV. The Preparation", "XII — Home"
        try! NSRegularExpression(pattern: "^([IVXLCDM]+)\\s*[.:)\u{2014}\u{2013}]\\s*(\\S.*)$")
    ]

    /// "3 min", "1 h 5 min" — reading time for `words` at `wpm`.
    static func duration(words: Int, wpm: Double) -> String {
        let minutes = Int((Double(max(words, 0)) / max(wpm, 50)).rounded())
        if minutes < 1 { return "<1 min" }
        if minutes < 60 { return "\(minutes) min" }
        let h = minutes / 60, m = minutes % 60
        return m == 0 ? "\(h) h" : "\(h) h \(m) min"
    }
}

/// Thin vertical progress line down the left edge of the contents: filled
/// (accent) for what has been read, track colour for the rest. The current
/// entry carries a dot at the reading position.
struct ContentsSpine: View {
    let fill: Double
    var marksPosition = false
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        GeometryReader { geo in
            let filled = geo.size.height * min(max(fill, 0), 1)
            ZStack(alignment: .top) {
                Rectangle().fill(settings.progressBarBackgroundColor)
                Rectangle()
                    .fill(settings.accentColor)
                    .frame(height: filled)
                if marksPosition {
                    Circle()
                        .fill(settings.accentColor)
                        .frame(width: 7, height: 7)
                        .position(x: geo.size.width / 2, y: min(max(filled, 3.5), geo.size.height - 3.5))
                }
            }
        }
        .frame(width: 2)
    }
}

/// Dotted leader between a contents title and its duration.
struct DottedLeader: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return p
    }
}

struct ContentsRow: View {
    let entry: ContentsEntry
    let showsNumeralColumn: Bool
    /// Dot on the spine at the reading position; defaults to the current entry.
    var marksPosition: Bool? = nil
    let onTap: () -> Void

    @ObservedObject private var settings = SettingsManager.shared

    static let spineInset: CGFloat = 18

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .lastTextBaseline, spacing: 0) {
                if showsNumeralColumn {
                    Text(entry.numeral ?? "")
                        .font(.custom("EBGaramond-Regular", size: isCurrent ? 17 : 16))
                        .foregroundColor(numeralColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(width: 40, alignment: .trailing)
                        .padding(.trailing, 14)
                }
                HStack(alignment: .lastTextBaseline, spacing: 8) {
                    Text(entry.name)
                        .font(.custom("EBGaramond-Regular", size: isCurrent ? 20.5 : 18))
                        .foregroundColor(titleColor)
                        // Always one line: a long title first eases down to
                        // the list's normal size, then ends in "…".
                        .lineLimit(1)
                        .minimumScaleFactor(isCurrent ? 18 / 20.5 : 1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    DottedLeader()
                        .stroke(leaderColor, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [0.1, 4]))
                        .frame(minWidth: 12, maxWidth: .infinity)
                        .frame(height: 2)
                        .alignmentGuide(.lastTextBaseline) { d in d[.bottom] + 3 }
                    Text(entry.duration)
                        .font(.custom("EBGaramond-Regular", size: 14))
                        .foregroundColor(durationColor)
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.leading, entry.indent)
            }
            .padding(.leading, Self.spineInset + 2 + (showsNumeralColumn ? 0 : 16))
            .padding(.trailing, 24)
            .padding(.vertical, isCurrent ? 15 : 11)
            .frame(minHeight: 44)
            .background(alignment: .leading) {
                ContentsSpine(fill: entry.spineFill, marksPosition: marksPosition ?? (entry.state == .current))
                    .padding(.leading, Self.spineInset)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityLabel(Text([entry.numeral, entry.name, entry.duration].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityAddTraits(entry.state == .current ? .isSelected : [])
    }

    private var lightTheme: Bool {
        switch settings.theme {
        case .black, .grey: return false
        default: return true
        }
    }

    /// The entry being read sits a step larger, with a little more air,
    /// so it stands out in the list without changing weight.
    private var isCurrent: Bool { entry.state == .current }

    private var numeralColor: Color {
        switch entry.state {
        case .current: return settings.accentColor
        case .read: return settings.mutedTextColor
        case .upcoming: return settings.secondaryTextColor
        }
    }

    private var titleColor: Color {
        switch entry.state {
        case .current: return settings.textColor
        case .read: return settings.mutedTextColor
        case .upcoming: return lightTheme ? Color(hex: "444444") : Color(hex: "AAAAAA")
        }
    }

    private var durationColor: Color {
        entry.state == .current ? settings.secondaryTextColor : settings.mutedTextColor
    }

    private var leaderColor: Color {
        settings.mutedTextColor.opacity(0.6)
    }
}

/// Part / Book heading between rules, centred like a printed contents page.
struct ContentsGroupHeader: View {
    let entry: ContentsEntry
    let onTap: () -> Void

    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                Rectangle().fill(settings.progressBarBackgroundColor).frame(height: 1)
                Text(entry.point.title)
                    .font(.custom("EBGaramond-Regular", size: 15).smallCaps())
                    .tracking(0.9)
                    .foregroundColor(settings.secondaryTextColor)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Rectangle().fill(settings.progressBarBackgroundColor).frame(height: 1)
            }
            .padding(.leading, ContentsRow.spineInset + 2 + 12)
            .padding(.trailing, 24)
            .padding(.top, 20)
            .padding(.bottom, 8)
            .background(alignment: .leading) {
                ContentsSpine(fill: entry.spineFill)
                    .padding(.leading, ContentsRow.spineInset)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}

// MARK: - Figure Row

private struct FigureRow: View {
    let figure: FigureAnnotation
    let onTap: () -> Void
    
    @ObservedObject private var settings = SettingsManager.shared
    
    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 16) {
                // Figure icon placeholder
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(iconBackgroundColor)
                        .frame(width: 44, height: 44)
                    
                    Image(systemName: "photo")
                        .font(.system(size: 18, weight: .light))
                        .foregroundColor(secondaryTextColor)
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    // Extract figure title from caption if possible (e.g. "Figure 1")
                    let titleText = extractFigureTitle(from: figure.caption)
                    
                    Text(titleText)
                        .font(.custom("EBGaramond-Regular", size: 16))
                        .foregroundColor(settings.textColor)
                    
                    if let caption = figure.caption {
                        Text(caption)
                            .font(.custom("EBGaramond-Regular", size: 13))
                            .foregroundColor(secondaryTextColor)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                
                Spacer()
                
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .light))
                    .foregroundColor(tertiaryTextColor)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Color.clear)
        }
        .buttonStyle(PlainButtonStyle())
    }
    
    // Simple heuristic to get "Figure 1" or "Exhibit A" for the title
    private func extractFigureTitle(from caption: String?) -> String {
        guard let text = caption else { return "Figure" }
        let components = text.components(separatedBy: CharacterSet(charactersIn: ":.- "))
        if components.count >= 2 {
            let firstWord = components[0].lowercased()
            if firstWord == "figure" || firstWord == "fig" || firstWord == "exhibit" {
                // Attempt to grab the first two words roughly
                let words = text.split(separator: " ")
                if words.count >= 2 {
                    let secondWord = words[1].trimmingCharacters(in: CharacterSet(charactersIn: ":.-"))
                    return "\(words[0]) \(secondWord)"
                }
            }
        }
        return "Figure" // Fallback
    }
    
    private var iconBackgroundColor: Color {
        switch settings.theme {
        case .cream: return Color(hex: "EAE8BD")
        case .white: return Color(hex: "E0E0E0")
        case .sage: return Color(hex: "A9D0B3")
        case .iceBlue: return Color(hex: "7AC0CD")
        case .cherry: return Color(hex: "E2908F")
        case .lilac: return Color(hex: "C69CC6")
        default: return Color(hex: "2A2A2A")
        }
    }
    
    private var secondaryTextColor: Color {
        switch settings.theme {
        case .cream, .white: return Color(hex: "444444")
        default: return Color(hex: "AAAAAA")
        }
    }
    
    private var tertiaryTextColor: Color {
        switch settings.theme {
        case .cream, .white: return Color(hex: "888888")
        default: return Color(hex: "666666")
        }
    }
}

// MARK: - History Row

private struct HistoryRow: View {
    let snapshot: PositionSnapshot
    let onTap: () -> Void

    @ObservedObject private var settings = SettingsManager.shared

    private var relativeTime: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: snapshot.date, relativeTo: Date())
    }

    private var kindIcon: String {
        snapshot.kind == .jumpDeparture ? "arrow.uturn.backward" : "bookmark"
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(iconBackgroundColor)
                        .frame(width: 44, height: 44)

                    Image(systemName: kindIcon)
                        .font(.system(size: 16, weight: .light))
                        .foregroundColor(secondaryTextColor)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if let label = snapshot.sectionLabel {
                            Text(label)
                                .font(.custom("EBGaramond-Regular", size: 15))
                                .foregroundColor(settings.textColor)
                        }
                        Text(relativeTime)
                            .font(.custom("EBGaramond-Regular", size: 13))
                            .foregroundColor(secondaryTextColor)
                    }

                    if !snapshot.snippet.isEmpty {
                        Text("\u{201C}\(snapshot.snippet)\u{2026}\u{201D}")
                            .font(.custom("EBGaramond-Regular", size: 13))
                            .foregroundColor(secondaryTextColor)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .light))
                    .foregroundColor(tertiaryTextColor)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Color.clear)
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var iconBackgroundColor: Color {
        switch settings.theme {
        case .cream: return Color(hex: "EAE8BD")
        case .white: return Color(hex: "E0E0E0")
        case .sage: return Color(hex: "A9D0B3")
        case .iceBlue: return Color(hex: "7AC0CD")
        case .cherry: return Color(hex: "E2908F")
        case .lilac: return Color(hex: "C69CC6")
        default: return Color(hex: "2A2A2A")
        }
    }

    private var secondaryTextColor: Color {
        switch settings.theme {
        case .cream, .white: return Color(hex: "444444")
        default: return Color(hex: "AAAAAA")
        }
    }

    private var tertiaryTextColor: Color {
        switch settings.theme {
        case .cream, .white: return Color(hex: "888888")
        default: return Color(hex: "666666")
        }
    }
}

#Preview {
    ChapterListView(
        viewModel: RSVPViewModel(),
        isPresented: .constant(true)
    )
}
