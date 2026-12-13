import Foundation

// MARK: - Heading Detection (plain text, RTF, PDF fallback)

/// Detects chapter headings in plain text. Works on the same paragraph pass
/// the reader uses (`TextTokenizer.tokenizeParagraphs`), so the word indices
/// it produces line up exactly with what RSVP and reading mode display.
struct HeadingDetector {

    enum Kind: Equatable {
        case markdown(Int)
        case part           // Part / Book / Volume — groups chapters
        case chapter        // Chapter / Letter / Canto / Prologue / Epilogue …
        case titledNumeral  // "IV. THE RED-HEADED LEAGUE"
        case numeral        // "IV." alone
        case caps           // short ALL-CAPS line (weakest signal)
    }

    struct Candidate {
        let title: String
        let wordIndex: Int
        let kind: Kind
    }

    /// Minimum body length (words) for a heading to count as a real section
    /// rather than a table-of-contents line.
    private static let tocBodyThreshold = 40

    static func createNavigationPoints(from text: String) -> [NavigationPoint] {
        let doc = TextTokenizer.tokenizeParagraphs(text)
        let totalWords = doc.words.count
        guard totalWords > 0 else { return [] }
        let rawParagraphs = text.components(separatedBy: "\n\n")
        let haveRaw = rawParagraphs.count == doc.paragraphs.count

        var candidates: [Candidate] = []
        for (i, para) in doc.paragraphs.enumerated() where !para.isEmpty {
            if para.wordCount <= 14 && para.paragraphText.count <= 100,
               let c = classify(para.paragraphText) {
                candidates.append(Candidate(title: c.title, wordIndex: para.wordStartIndex, kind: c.kind))
                continue
            }
            // A heading on the first line of a hard-wrapped paragraph
            // ("CHAPTER I.\nIt was a dark…") — strong keyword headings only,
            // and not when the next line is a heading too (that's a TOC list).
            guard haveRaw else { continue }
            let lines = rawParagraphs[i]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let firstLine = lines.first ?? ""
            if lines.count > 1, !firstLine.isEmpty, firstLine.count <= 60,
               let c = classify(firstLine), c.kind == .part || c.kind == .chapter {
                if classify(lines[1]) == nil {
                    candidates.append(Candidate(title: c.title, wordIndex: para.wordStartIndex, kind: c.kind))
                }
                continue
            }
            // Label run into the paragraph with no line break, as PDF text
            // often comes out: "Chapter 7 On my return, I found…".
            if let label = inlineLabel(para.paragraphText) {
                candidates.append(Candidate(title: label, wordIndex: para.wordStartIndex, kind: .chapter))
            }
        }

        func isStrong(_ k: Kind) -> Bool {
            switch k {
            case .markdown, .part, .chapter: return true
            default: return false
            }
        }

        // Pick the most reliable tier that gives a usable structure.
        var chosen: [Candidate] = []
        let strong = dropTOCRuns(candidates.filter { isStrong($0.kind) }, totalWords: totalWords)
        if strong.count >= 2 {
            chosen = strong
        } else {
            let numerals = dropTOCRuns(candidates.filter { $0.kind == .titledNumeral || $0.kind == .numeral }, totalWords: totalWords)
            if numerals.count >= 3 {
                chosen = numerals
            } else {
                let caps = dropTOCRuns(candidates.filter { $0.kind == .caps }, totalWords: totalWords)
                // ALL-CAPS lines are noisy (letters, signs, shouting) — require
                // them to look like a real chapter series.
                if caps.count >= 3 && totalWords / caps.count >= 500 {
                    chosen = caps
                }
            }
        }
        guard !chosen.isEmpty else { return [] }

        let hasParts = chosen.contains { $0.kind == .part }
        let hasTitledNumerals = chosen.contains { $0.kind == .titledNumeral }
        let hasBareNumerals = chosen.contains { $0.kind == .numeral }
        let points = chosen.map { c -> NavigationPoint in
            let level: Int
            switch c.kind {
            case .markdown(let l): level = l
            case .part: level = 1
            case .chapter: level = hasParts ? 2 : 1
            case .numeral: level = (hasTitledNumerals && hasBareNumerals) ? 2 : 1
            default: level = 1
            }
            return NavigationPoint(title: c.title, wordStartIndex: c.wordIndex,
                                   wordEndIndex: c.wordIndex, type: .heading, level: level)
        }
        return ChapterCleaner.normalize(points, totalWords: totalWords)
    }

    /// Removes table-of-contents blocks: runs of 3+ headings with almost no
    /// text between them. Also removes the TOC's last line, which is followed
    /// by front matter rather than another TOC line.
    private static func dropTOCRuns(_ list: [Candidate], totalWords: Int) -> [Candidate] {
        guard !list.isEmpty else { return list }
        let body = list.indices.map { i in
            (i + 1 < list.count ? list[i + 1].wordIndex : totalWords) - list[i].wordIndex
        }
        var drop = Set<Int>()
        var i = 0
        while i < list.count {
            guard body[i] < tocBodyThreshold else { i += 1; continue }
            var j = i
            while j < list.count && body[j] < tocBodyThreshold { j += 1 }
            if j - i >= 3 {
                for k in i..<j { drop.insert(k) }
                if j < list.count {
                    // list[j] is either the TOC's last line or the real first
                    // heading. The real first heading repeats the TOC's first
                    // entry; a TOC tail repeats some later heading instead.
                    let t = HeadingMatcher.normalize(list[j].title)
                    let firstTOC = HeadingMatcher.normalize(list[i].title)
                    if t != firstTOC && list[(j + 1)...].contains(where: { HeadingMatcher.normalize($0.title) == t }) {
                        drop.insert(j)
                    }
                }
            }
            i = j
        }
        // A short entry near the start whose title recurs later is a TOC line
        // (TOCs split into blocks, e.g. one per Book, evade the run check).
        let earlyLimit = max(totalWords * 15 / 100, 2000)
        for k in list.indices where !drop.contains(k) && body[k] < 300 && list[k].wordIndex < earlyLimit {
            let t = HeadingMatcher.normalize(list[k].title)
            if list[(k + 1)...].contains(where: { HeadingMatcher.normalize($0.title) == t }) {
                drop.insert(k)
            }
        }
        // Back-to-back duplicates (a heading repeated on two lines): keep the later.
        var result: [Candidate] = []
        for (k, c) in list.enumerated() where !drop.contains(k) {
            if let last = result.last, c.wordIndex - last.wordIndex < tocBodyThreshold,
               HeadingMatcher.normalize(last.title) == HeadingMatcher.normalize(c.title) {
                result.removeLast()
            }
            result.append(c)
        }
        return result
    }

    // MARK: - Classification

    private static let numberPattern =
        "(?:\\d{1,3}|[ivxlcdm]{1,7}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|" +
        "thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty[a-z-]*|thirty[a-z-]*|" +
        "forty[a-z-]*|fifty[a-z-]*|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|" +
        "eleventh|twelfth|last|final|the\\s+[a-z]+)"

    private static let partRegex = try! NSRegularExpression(
        pattern: "^(?:part|book|volume|vol\\.)\\s+\(numberPattern)(?=$|[\\s.:,;\\]\\-\u{2014}\u{2013}])(.*)$",
        options: [.caseInsensitive])
    private static let chapterRegex = try! NSRegularExpression(
        pattern: "^(?:chapter|chap\\.|letter|canto|stave|act|scene)\\s+\(numberPattern)(?=$|[\\s.:,;\\]\\-\u{2014}\u{2013}])(.*)$",
        options: [.caseInsensitive])
    private static let standaloneRegex = try! NSRegularExpression(
        pattern: "^(?:prologue|epilogue|preface|introduction|foreword|afterword|postscript|conclusion|appendix)(?=$|[\\s.:\\-\u{2014}\u{2013}])(.*)$",
        options: [.caseInsensitive])
    private static let titledNumeralRegex = try! NSRegularExpression(
        pattern: "^(?:[IVXLC]{1,7}|\\d{1,3})\\.\\s+(.+)$")
    private static let numeralRegex = try! NSRegularExpression(
        pattern: "^(?:[IVXLC]{1,7}|\\d{1,3})\\.?$")

    private static func matches(_ regex: NSRegularExpression, _ s: String) -> String? {
        let ns = s as NSString
        guard let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        // Return the trailing capture (text after the label), "" if none.
        let last = m.range(at: m.numberOfRanges - 1)
        return last.location == NSNotFound ? "" : ns.substring(with: last)
    }

    /// The text after a heading label must look like a title, not a sentence.
    private static func restLooksLikeTitle(_ rest: String) -> Bool {
        let trimmed = rest.trimmingCharacters(in: CharacterSet(charactersIn: " .:;-\u{2014}\u{2013}]"))
        guard let first = trimmed.unicodeScalars.first else { return true }
        if trimmed.hasSuffix(",") || trimmed.hasSuffix(";") { return false }
        guard trimmed.split(separator: " ").count <= 12 else { return false }
        if CharacterSet.lowercaseLetters.contains(first) {
            // A subtitle after a dash or colon may open with a small word,
            // as in "Book the Second—the Golden Thread"; a sentence won't be
            // in title case.
            let opensWithSeparator = rest.drop(while: { $0 == " " }).first.map { ":\u{2014}\u{2013}-".contains($0) } ?? false
            return opensWithSeparator && isTitleCase(trimmed)
        }
        return true
    }

    private static func isTitleCase(_ s: String) -> Bool {
        let words = s.split(separator: " ").map { $0.trimmingCharacters(in: .punctuationCharacters) }
        let significant = words.filter { $0.count > 3 }
        guard !significant.isEmpty else {
            return words.first.map { $0.first?.isUppercase ?? false } ?? false
        }
        let capped = significant.filter { $0.first?.isUppercase ?? false }.count
        return Double(capped) / Double(significant.count) >= 0.8
    }

    private static let midParagraphLabelRegex = try! NSRegularExpression(
        pattern: "(?<=[.!?\u{201D}\"\u{2019})])[ \\t]+(?=(?:CHAPTER|Chapter|LETTER|Letter|PART|Part)\\s+(?:\\d{1,3}|[IVXLC]{1,7})\\.?\\s+[A-Z\u{201C}\"\u{2018}_])")

    /// PDF text extraction often runs a chapter heading into the end of the
    /// previous paragraph ("…wrecked it—thus! Chapter 1 I am by birth…").
    /// Re-insert the paragraph break before such labels. Only whitespace
    /// changes, so word indices are unaffected.
    static func splitRunInChapterLabels(_ text: String) -> String {
        midParagraphLabelRegex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "\n\n")
    }

    private static let inlineLabelRegex = try! NSRegularExpression(
        pattern: "^((?i:chapter|letter)\\s+(?:\\d{1,3}|[IVXLC]{1,7}))\\.?\\s+[A-Z\u{201C}\"\u{2018}_]")

    private static func inlineLabel(_ paragraph: String) -> String? {
        let ns = paragraph as NSString
        guard let m = inlineLabelRegex.firstMatch(in: paragraph, range: NSRange(location: 0, length: min(ns.length, 60))) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    static func classify(_ line: String) -> (title: String, kind: Kind)? {
        let s = ChapterCleaner.collapseWhitespace(line)
        guard !s.isEmpty, s.count <= 100 else { return nil }
        let title = tidy(s)

        // Markdown "# Heading"
        if s.hasPrefix("#") {
            let level = s.prefix(while: { $0 == "#" }).count
            let rest = s.dropFirst(level).trimmingCharacters(in: .whitespaces)
            if (1...6).contains(level) && !rest.isEmpty { return (rest, .markdown(level)) }
            return nil
        }
        if let rest = matches(partRegex, s), restLooksLikeTitle(rest) { return (title, .part) }
        if let rest = matches(chapterRegex, s), restLooksLikeTitle(rest) { return (title, .chapter) }
        if let rest = matches(standaloneRegex, s), s.count <= 60, restLooksLikeTitle(rest) { return (title, .chapter) }
        if matches(numeralRegex, s) != nil { return (title, .numeral) }
        if let rest = matches(titledNumeralRegex, s) {
            let r = rest.trimmingCharacters(in: .whitespaces)
            let letters = r.filter(\.isLetter)
            let allCaps = !letters.isEmpty && letters.allSatisfy(\.isUppercase)
            if r.split(separator: " ").count <= 10, !r.hasSuffix(","), !r.hasSuffix(";"),
               allCaps || isTitleCase(r) {
                return (title, .titledNumeral)
            }
            return nil
        }
        // Short ALL-CAPS line
        let letters = s.filter(\.isLetter)
        if letters.count >= 3, letters.allSatisfy(\.isUppercase),
           s.split(separator: " ").count <= 8,
           let first = s.unicodeScalars.first, !"\"“‘'([".unicodeScalars.contains(first),
           !s.hasSuffix(","), !s.hasSuffix(";"), !s.hasSuffix(":"),
           s.range(of: "GUTENBERG", options: .caseInsensitive) == nil {
            return (title, .caps)
        }
        return nil
    }

    /// Display form of a heading line: drop a trailing period after a label.
    private static func tidy(_ s: String) -> String {
        var t = s.trimmingCharacters(in: CharacterSet(charactersIn: "[]() "))
        if t.hasSuffix(".") && !t.hasSuffix("...") { t.removeLast() }
        return t
    }
}

// MARK: - Chapter list normalization

/// Turns raw navigation points from any parser into a clean, contiguous
/// chapter list: sorted, deduplicated, tiny stray entries merged away, and
/// covering the whole text.
enum ChapterCleaner {
    /// Entries shorter than this (title pages, stray captions) are merged
    /// into a neighbour unless they head a group of nested entries.
    static let minWords = 25

    static func collapseWhitespace(_ s: String) -> String {
        s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func cleanTitle(_ t: String) -> String {
        var s = collapseWhitespace(t)
        // Caption text glued in front of a chapter label, as in some TOCs:
        // "He rode a black horse. CHAPTER III." → "CHAPTER III."
        if let r = s.range(of: "\\b(?:CHAPTER|Chapter)\\s+[IVXLCDM\\d]+\\b", options: .regularExpression),
           r.lowerBound > s.startIndex {
            let before = s[s.startIndex..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            if before.hasSuffix(".") || before.hasSuffix("”") || before.hasSuffix("\"") || before.hasSuffix("!") || before.hasSuffix("?") {
                s = String(s[r.lowerBound...])
            }
        }
        return s
    }

    private static let epilogueGroupRegex = try! NSRegularExpression(
        pattern: "^(?:(?:first|second|third|fourth)\\s+)?(?:epilogue|prologue)\\b", options: [.caseInsensitive])
    private static let backMatterRegex = try! NSRegularExpression(
        pattern: "^(?:acknowledg|about the (?:author|book|translator)|notes\\b|endnotes|footnotes|appendix|glossary|index\\b|bibliography|colophon|copyright|uncopyright|imprint|afterword|also by|further reading|references\\b)",
        options: [.caseInsensitive])

    private static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// Flat TOCs often list "PART I" / "BOOK ONE" as siblings of the chapters
    /// they contain. Nest those chapters one level under their group title,
    /// until the next group title or back-matter entry.
    private static func nestFlatGroups<P>(_ ps: inout [P]) where P: ChapterLevelled {
        var i = 0
        while i < ps.count {
            let kind = HeadingDetector.classify(ps[i].title)?.kind
            let isPart = kind == .part
            let isEpilogue = matches(epilogueGroupRegex, ps[i].title)
            guard isPart || isEpilogue else { i += 1; continue }
            let level = ps[i].level
            if i + 1 < ps.count && ps[i + 1].level > level { i += 1; continue } // already nested
            var j = i + 1
            while j < ps.count && ps[j].level == level {
                let t = ps[j].title
                let k = HeadingDetector.classify(t)?.kind
                if k == .part || matches(epilogueGroupRegex, t) || matches(backMatterRegex, t) { break }
                if j + 1 < ps.count && ps[j + 1].level > level { break }   // a group of its own
                // Under an epilogue/prologue, only nest entries that look like chapters.
                if isEpilogue && !(k == .chapter || k == .numeral || k == .titledNumeral) { break }
                ps[j].level = level + 1
                j += 1
            }
            i = max(j, i + 1)
        }
    }

    /// Moves each point to where its title actually appears in the text, near
    /// its estimated position. PDF outlines only give a page, and the PDF
    /// word counting differs slightly from the reader's, so starts land at
    /// the page top or a few words off.
    static func snapToTitles(_ points: [NavigationPoint], words: [String], paragraphStarts: Set<Int>) -> [NavigationPoint] {
        guard !points.isEmpty, !words.isEmpty else { return points }
        var normCache: [Int: String] = [:]
        func norm(_ i: Int) -> String {
            if let c = normCache[i] { return c }
            let n = HeadingMatcher.normalize(words[i])
            normCache[i] = n
            return n
        }
        func titleStarts(at k: Int, _ target: String) -> Bool {
            var acc = ""
            var i = k
            while acc.count < target.count && i < words.count && i < k + 40 {
                acc += norm(i)
                if !target.hasPrefix(acc) { return false }
                i += 1
            }
            return acc.hasPrefix(target)
        }
        let sectionNumber = try! NSRegularExpression(pattern: "^(?:\\d+(?:\\.\\d+)*\\.?|[IVXLC]+\\.|Chapter|CHAPTER|Section|SECTION|Part|PART)$")
        /// Looks like a heading occurrence rather than a mention in prose:
        /// starts a paragraph, follows a section number, or follows a page-
        /// number/sentence end — and is capitalized like the title.
        func headingLike(_ k: Int, title: String) -> Bool {
            guard let tc = title.first(where: \.isLetter), let wc = words[k].first(where: \.isLetter),
                  tc.isUppercase == wc.isUppercase else { return false }
            if paragraphStarts.contains(k) || k == 0 { return true }
            let prev = words[k - 1]
            if sectionNumber.firstMatch(in: prev, range: NSRange(location: 0, length: (prev as NSString).length)) != nil { return true }
            if let last = prev.last, last.isNumber || ".!?:\u{201D}\"".contains(last) { return true }
            return false
        }
        var result: [NavigationPoint] = []
        var lastStart = -1
        for (idx, p) in points.enumerated() {
            let target = HeadingMatcher.normalize(p.title)
            var snapped = p.wordStartIndex
            if target.count >= 3, let first = target.first {
                // Never search past the next entry's estimated start — running
                // headers repeat titles further into a chapter.
                var forwardLimit = min(words.count, p.wordStartIndex + 900)
                if let next = points[(idx + 1)...].first(where: { $0.wordStartIndex > p.wordStartIndex }) {
                    forwardLimit = min(forwardLimit, next.wordStartIndex)
                }
                let lower = max(lastStart + 1, p.wordStartIndex - 150, 0)
                var best: (k: Int, cost: Int)?
                if lower < forwardLimit {
                    for k in lower..<forwardLimit {
                        guard let c = norm(k).first, c == first, titleStarts(at: k, target),
                              headingLike(k, title: p.title) else { continue }
                        // Headings usually sit just after a page start; matches
                        // before it cost double.
                        let cost = k >= p.wordStartIndex ? k - p.wordStartIndex : (p.wordStartIndex - k) * 2
                        if best == nil || cost < best!.cost { best = (k, cost) }
                    }
                }
                if let best { snapped = best.k }
            }
            if snapped <= lastStart { snapped = max(p.wordStartIndex, lastStart + 1) }
            lastStart = snapped
            result.append(NavigationPoint(title: p.title, wordStartIndex: snapped, wordEndIndex: p.wordEndIndex,
                                          type: p.type, level: p.level))
        }
        return result
    }

    static func normalize(_ input: [NavigationPoint], totalWords: Int) -> [NavigationPoint] {
        guard totalWords > 0, !input.isEmpty else { return [] }
        struct P: ChapterLevelled { var title: String; var start: Int; var level: Int; var type: NavigationType }

        var ps: [P] = input.enumerated()
            .filter { $0.element.wordStartIndex < totalWords }
            .sorted {
                $0.element.wordStartIndex != $1.element.wordStartIndex
                    ? $0.element.wordStartIndex < $1.element.wordStartIndex
                    : $0.offset < $1.offset
            }
            .map { P(title: cleanTitle($0.element.title), start: max(0, $0.element.wordStartIndex),
                     level: max(1, $0.element.level ?? 1), type: $0.element.type) }
            .filter { !$0.title.isEmpty }
        guard !ps.isEmpty else { return [] }

        // Several entries at one position (a Part and its first chapter
        // sharing an anchor): keep the last — the most specific.
        var dedup: [P] = []
        for p in ps {
            if let last = dedup.last, last.start == p.start {
                dedup[dedup.count - 1] = p
            } else {
                dedup.append(p)
            }
        }
        ps = dedup

        // Shallowest level becomes 1.
        if let minLevel = ps.map(\.level).min(), minLevel > 1 {
            for i in ps.indices { ps[i].level -= minLevel - 1 }
        }

        nestFlatGroups(&ps)

        // Merge tiny entries. A tiny entry that heads deeper entries ("PART I"
        // right before its "CHAPTER I") is a group header and stays.
        var changed = true
        while changed && ps.count > 1 {
            changed = false
            for i in ps.indices {
                let end = i + 1 < ps.count ? ps[i + 1].start : totalWords
                guard end - ps[i].start < minWords else { continue }
                if i + 1 < ps.count && ps[i + 1].level > ps[i].level { continue }
                if i == 0 {
                    // Leading title-page fragments fold into what follows.
                    ps[1].start = ps[0].start
                }
                // Otherwise the previous entry absorbs it, so jumps to the
                // next entry still land exactly on its heading.
                ps.remove(at: i)
                changed = true
                break
            }
        }

        // Cover the start of the text.
        if ps[0].start > 0 {
            if ps[0].start < 150 {
                ps[0].start = 0
            } else {
                ps.insert(P(title: "Beginning", start: 0, level: 1, type: ps[0].type), at: 0)
            }
        }

        return ps.enumerated().map { i, p in
            NavigationPoint(title: p.title, wordStartIndex: p.start,
                            wordEndIndex: i + 1 < ps.count ? ps[i + 1].start : totalWords,
                            type: p.type, level: p.level)
        }
    }
}

protocol ChapterLevelled {
    var title: String { get }
    var level: Int { get set }
}

// MARK: - Project Gutenberg boilerplate

/// Strips the Project Gutenberg header (everything up to the "*** START OF …"
/// line) and the license after "*** END OF …", so books open at their real
/// beginning and RSVP never plays the license.
enum GutenbergCleaner {
    private static let startPattern = "(?:\\*{3}\\s*)?START OF (?:THE|THIS) PROJECT GUTENBERG E-?BOOK"
    private static let endPattern = "(?:\\*{3}\\s*)?END OF (?:THE|THIS) PROJECT GUTENBERG E-?BOOK"
    private static let oldEndPattern = "^\\s*End of (?:the )?Project Gutenberg"
    private static let creditPattern = "^\\s*(?:Produced by|E-?text prepared by|This e-?book was produced|Transcribed from)"

    /// Returns nil when the text has no Gutenberg markers.
    static func strip(text: String, navigationPoints: [NavigationPoint]) -> (text: String, navigationPoints: [NavigationPoint], removedPrefixWords: Int, keptWords: Int)? {
        guard text.range(of: "Project Gutenberg", options: .caseInsensitive) != nil else { return nil }
        let paras = text.components(separatedBy: "\n\n")
        let n = paras.count
        func has(_ i: Int, _ pattern: String) -> Bool {
            paras[i].range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }

        var startIdx: Int?
        for i in 0..<min(n, max(60, n * 4 / 10)) where has(i, startPattern) {
            startIdx = i
            break
        }
        var endIdx: Int?
        let endSearchFloor = max(0, n * 6 / 10)
        for i in stride(from: n - 1, through: endSearchFloor, by: -1) where has(i, endPattern) {
            endIdx = i
        }
        if endIdx == nil {
            for i in stride(from: n - 1, through: endSearchFloor, by: -1) where has(i, oldEndPattern) {
                endIdx = i
            }
        }
        guard startIdx != nil || endIdx != nil else { return nil }

        var cut = (startIdx ?? -1) + 1
        // Skip a producer-credit line and blank paragraphs right after START.
        if let s = startIdx {
            while cut < n && cut <= s + 3 {
                let t = paras[cut].trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty || has(cut, creditPattern) { cut += 1 } else { break }
            }
        }
        let endCut = endIdx ?? n
        guard cut < endCut else { return nil }

        let prefixWords = cut > 0
            ? TextTokenizer.tokenizeParagraphs(paras[0..<cut].joined(separator: "\n\n")).words.count
            : 0
        let kept = paras[cut..<endCut].joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kept.isEmpty else { return nil }
        let keptWords = TextTokenizer.tokenizeParagraphs(kept).words.count

        let shifted: [NavigationPoint] = navigationPoints.compactMap { p in
            guard p.title.range(of: "Project Gutenberg", options: .caseInsensitive) == nil else { return nil }
            let start = p.wordStartIndex - prefixWords
            let end = min(keptWords, p.wordEndIndex - prefixWords)
            guard end > 0, start < keptWords else { return nil }
            return NavigationPoint(title: p.title, wordStartIndex: max(0, start), wordEndIndex: end,
                                   type: p.type, level: p.level)
        }
        return (kept, shifted, prefixWords, keptWords)
    }
}

/// Verifies that a paragraph plausibly IS the heading a NavigationPoint claims —
/// nav-point word indices are computed by the parsers with their own word
/// counting, which can drift from the reader's tokenization, so index equality
/// alone must never grant heading styling.
struct HeadingMatcher {

    /// Lowercased, diacritic-folded, alphanumerics only, spaces removed —
    /// so "Chapter 1: The Beginning" and "CHAPTER 1  THE BEGINNING" agree.
    static func normalize<S: StringProtocol>(_ s: S) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
    }

    /// True when the paragraph's opening text plausibly matches the nav title.
    /// Matching is anchored to the paragraph start — a body paragraph merely
    /// containing the title mid-text must not match.
    static func paragraphStartMatchesTitle(paragraphPrefix: String, title: String) -> Bool {
        let nt = normalize(title)
        // Too short to verify meaningfully (e.g. "I", "1") — don't suppress.
        guard nt.count >= 3 else { return true }
        let np = normalize(paragraphPrefix)
        if np.hasPrefix(nt) { return true }
        // Title longer than the paragraph text (e.g. NCX "Chapter 1: The
        // Beginning" vs heading text "Chapter 1") — require enough of the
        // paragraph to make the prefix meaningful.
        if np.count >= 4 && nt.hasPrefix(np) { return true }
        // NCX-style "Chapter 1: The Beginning" vs body text "THE BEGINNING".
        if np.count >= 3 && nt.hasSuffix(np) { return true }
        return false
    }
}
