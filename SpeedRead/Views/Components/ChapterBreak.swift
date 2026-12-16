import Foundation

/// A pause between chapters in speed reading: the chapter's last word holds,
/// then a title card shows the next chapter's name before the first word.
/// The heading's own words are skipped so they aren't read twice.
struct ChapterBreak: Equatable {
    /// Word index where the new chapter (or its Part/Book group) starts.
    let startIndex: Int
    /// First word after the heading — where reading resumes after the card.
    let resumeIndex: Int
    /// The Part/Book a chapter opens, shown small above it ("Book the First").
    let context: String?
    /// "Chapter II", "Part 3"… shown small; nil when the title has no label.
    let label: String?
    /// The chapter's name ("The Council with the Munchkins").
    let name: String

    /// The card and the words never share the screen, in either direction.
    /// Quiet time between one leaving and the other arriving.
    static let handoffGap: Double = 0.08
    /// Entering the card: the chapter's last word fades out, then the card
    /// fades in once it's fully gone.
    static let wordHideDuration: Double = 0.2
    static let cardRevealDelay: Double = wordHideDuration + handoffGap
    static let cardRevealDuration: Double = 0.4
    /// Leaving the card: it fades out, then the chapter's first word comes
    /// in once the card is fully gone, almost as a snap like every other
    /// word, so it gets the same time on screen as any word and the second
    /// follows in normal rhythm.
    static let cardFadeOut: Double = 0.3
    static let wordRevealDelay: Double = cardFadeOut + handoffGap
    static let wordRevealDuration: Double = 0.05

    /// How long the card stays up: long enough to read the title, never a
    /// stall.
    var displaySeconds: Double {
        let chars = (context?.count ?? 0) + (label?.count ?? 0) + name.count
        return min(2.6, 1.4 + Double(chars) * 0.02)
    }

    // MARK: - Planning

    /// An entry shorter than this that heads deeper entries is only a
    /// heading ("PART I"). Same value as ChapterCleaner.minWords, which isn't
    /// built into every target this file is (it lives in Components).
    private static let groupHeaderMaxWords = 25

    /// Breaks keyed by the word index that triggers them. Only real chapter
    /// starts count: a top-level entry, or one whose parent is just a heading
    /// ("PART I" holding chapters). Sub-sections inside a chapter, word-count
    /// pages and the very start of the book never break.
    static func plan(points: [NavigationPoint],
                     paragraphs: [ParagraphTokenization]) -> [Int: ChapterBreak] {
        let points = points.sorted { $0.wordStartIndex < $1.wordStartIndex }
        guard !points.isEmpty, !paragraphs.isEmpty else { return [:] }

        func level(_ i: Int) -> Int { points[i].level ?? 1 }
        func isGroupHeader(_ i: Int) -> Bool {
            i + 1 < points.count
                && points[i].wordCount < groupHeaderMaxWords
                && level(i + 1) > level(i)
        }
        func qualifies(_ i: Int) -> Bool {
            guard points[i].type != .page, points[i].wordStartIndex > 0 else { return false }
            // Nearest earlier entry one level up is this entry's parent.
            var j = i - 1
            while j >= 0, level(j) >= level(i) { j -= 1 }
            return j < 0 || isGroupHeader(j)
        }

        var breaks: [Int: ChapterBreak] = [:]
        var lastResume = 0
        var i = 0
        while i < points.count {
            defer { i += 1 }
            let point = points[i]
            guard point.wordStartIndex >= lastResume, qualifies(i) else { continue }

            // A "PART I" heading straight before its first chapter: one card.
            if isGroupHeader(i) {
                let child = points[i + 1]
                let resume = headingEnd(from: point.wordStartIndex,
                                        matching: [point.title, child.title],
                                        paragraphs: paragraphs)
                if resume >= child.wordStartIndex {
                    let (label, name) = split(child.title)
                    breaks[point.wordStartIndex] = ChapterBreak(
                        startIndex: point.wordStartIndex,
                        resumeIndex: resume,
                        context: displayCase(point.title),
                        label: label, name: name)
                    lastResume = resume
                    i += 1 // the child is covered by this card
                    continue
                }
            }

            let resume = headingEnd(from: point.wordStartIndex,
                                    matching: [point.title],
                                    paragraphs: paragraphs)
            let (label, name) = split(point.title)
            breaks[point.wordStartIndex] = ChapterBreak(
                startIndex: point.wordStartIndex, resumeIndex: resume,
                context: nil, label: label, name: name)
            lastResume = resume
        }
        return breaks
    }

    /// Where the heading ends: skips the short paragraphs at `start` that
    /// spell out the titles, in order (letters and digits only, so
    /// "CHAPTER I." + "Down the Rabbit-Hole" matches "CHAPTER I. Down the
    /// Rabbit-Hole"). Stops at the first paragraph that doesn't match, so
    /// body text is never skipped; returns `start` when nothing matches.
    static func headingEnd(from start: Int, matching titles: [String],
                           paragraphs: [ParagraphTokenization]) -> Int {
        var remaining = titles.map(letters).joined()
        guard !remaining.isEmpty,
              var p = firstParagraph(startingAt: start, in: paragraphs) else { return start }
        var resume = start
        var matched = 0
        while p < paragraphs.count, matched < 4, !remaining.isEmpty {
            let para = paragraphs[p]
            p += 1
            if para.isEmpty || para.wordCount == 0 { continue }
            guard para.wordCount <= 24 else { break }
            let text = letters(para.paragraphText)
            guard !text.isEmpty, remaining.hasPrefix(text) else { break }
            remaining.removeFirst(text.count)
            resume = para.wordStartIndex + para.wordCount
            matched += 1
        }
        return resume
    }

    private static func firstParagraph(startingAt index: Int,
                                       in paragraphs: [ParagraphTokenization]) -> Int? {
        var lo = 0, hi = paragraphs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if paragraphs[mid].wordStartIndex < index { lo = mid + 1 } else { hi = mid }
        }
        // Empty paragraphs share a start index with the next one; any of
        // them starting exactly here is the heading.
        guard lo < paragraphs.count, paragraphs[lo].wordStartIndex == index else { return nil }
        return lo
    }

    static func letters(_ s: String) -> String {
        String(String.UnicodeScalarView(
            s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    // MARK: - Title display

    private static let labelPattern: NSRegularExpression = {
        let numberWords = "one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|thirteenth|fourteenth|fifteenth|sixteenth|seventeenth|eighteenth|nineteenth|twentieth|last|final"
        let kinds = "chapter|chap\\.?|part|book|section|letter|canto|act|scene|stave|volume|vol\\.?|episode|lesson"
        let pattern = "^\\s*((?:\(kinds))\\s+(?:the\\s+)?(?:[ivxlcdm]+\\b|\\d+\\b|(?:\(numberWords))(?:[-\\s](?:\(numberWords)))?\\b)|[ivxlcdm]{1,7}\\.|\\d+(?:\\.\\d+)*\\.?(?=\\s))\\s*[.:—–-]?\\s*"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// "CHAPTER II. THE SECRET OF GABRIEL SYME" → ("CHAPTER II", "The Secret
    /// of Gabriel Syme"). A title that is only a label ("Chapter One", "II.")
    /// comes back whole as the name.
    static func split(_ title: String) -> (label: String?, name: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = trimmed as NSString
        if let m = labelPattern.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
            let rest = ns.substring(from: m.range.upperBound)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.contains(where: { $0.isLetter || $0.isNumber }) {
                let label = ns.substring(with: m.range(at: 1))
                    .trimmingCharacters(in: CharacterSet(charactersIn: ".:—–- "))
                return (label, displayCase(rest))
            }
            // Only a label ("II.", "Chapter One"): show it, minus the dot.
            let whole = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".:—–- "))
            return (nil, displayCase(whole.isEmpty ? trimmed : whole))
        }
        return (nil, displayCase(trimmed))
    }

    private static let smallWords: Set<String> = [
        "a", "an", "and", "as", "at", "but", "by", "for", "from", "in", "into",
        "nor", "of", "on", "or", "the", "to", "with", "vs", "via", "upon"
    ]

    private static let romanNumeral = "^M{0,3}(CM|CD|D?C{0,3})(XC|XL|L?X{0,3})(IX|IV|V?I{0,3})$"

    /// ALL-CAPS titles read as shouting on the card; give them title case.
    /// Anything already in mixed case is left exactly as the book has it.
    static func displayCase(_ s: String) -> String {
        let lettersOnly = s.filter(\.isLetter)
        guard lettersOnly.count > 3, lettersOnly == lettersOnly.uppercased() else { return s }
        let words = s.split(separator: " ", omittingEmptySubsequences: false)
        return words.enumerated().map { idx, raw -> String in
            let word = String(raw)
            let bare = word.lowercased().filter(\.isLetter)
            // Roman numerals stay as they are ("LOUIS XIV").
            let upperLetters = String(word.filter(\.isLetter))
            if bare.count >= 2,
               upperLetters.range(of: romanNumeral, options: .regularExpression) != nil {
                return word
            }
            if idx > 0, idx < words.count - 1, smallWords.contains(bare) {
                return word.lowercased()
            }
            return word.lowercased()
                .split(separator: "-", omittingEmptySubsequences: false)
                .map { part -> String in
                    guard let first = part.firstIndex(where: \.isLetter) else { return String(part) }
                    return part[..<first] + part[first].uppercased() + part[part.index(after: first)...]
                }
                .joined(separator: "-")
        }.joined(separator: " ")
    }
}
