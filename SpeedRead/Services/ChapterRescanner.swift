import Foundation

/// Re-runs chapter detection on a book that's already in the library,
/// without losing the reader's place.
///
/// Books imported by older versions keep whatever chapters (and Project
/// Gutenberg boilerplate) the parser of the day produced. A re-scan builds a
/// fresh text + chapter list with the current pipeline, then carries every
/// stored word index (reading position, jump history, figures) across to the
/// new text by matching the actual words around it, not by arithmetic. If the
/// reading position can't be located with confidence the re-scan is refused
/// and nothing changes.
///
/// Sources, in order of preference:
/// 1. The original file, when its security-scoped bookmark still resolves
///    (books opened from Files or a linked folder) — gets everything the new
///    parsers know (nested EPUB TOCs, PDF outline snapping, …).
/// 2. The stored text (Explore downloads, shared items, moved/deleted
///    files) — gets Gutenberg stripping, chapter normalization and the new
///    heading detector.
enum ChapterRescanner {

    struct Plan {
        let documentId: UUID
        /// The document's position/size when the plan was made. The commit
        /// is refused if either changed in the meantime.
        let expectedWordIndex: Int
        let expectedTotalWords: Int
        /// New text, or nil when the text is unchanged (only chapters moved).
        let newText: String?
        let navigationPoints: [NavigationPoint]
        let figureAnnotations: [FigureAnnotation]
        let positionHistory: [PositionSnapshot]
        let currentWordIndex: Int
        let totalWords: Int
        let usedOriginalFile: Bool
        /// Nothing would change.
        let isNoOp: Bool
        /// Words around the position before/after, for verification/logging.
        let positionBefore: String
        let positionAfter: String
    }

    enum Failure: Error, Equatable {
        case positionNotFound
        case originalUnavailable
    }

    /// - originalOnly: only re-read the original file (no stored-text fallback).
    static func plan(for doc: ReadingDocument, storedText: String, originalOnly: Bool = false) -> Result<Plan, Failure> {
        let oldWords = TextTokenizer.tokenizeParagraphs(storedText).words

        var candidates: [(result: DocumentParser.ParseResult, fromOriginal: Bool)] = []
        if let original = parseOriginalFile(bookmark: doc.sourceBookmark), !original.text.isEmpty {
            candidates.append((original, true))
        } else if originalOnly {
            return .failure(.originalUnavailable)
        }
        if !originalOnly {
            candidates.append((DocumentParser.reprocessStoredText(storedText, navigationPoints: doc.navigationPoints), false))
        }

        for candidate in candidates {
            if let plan = makePlan(doc: doc, storedText: storedText, oldWords: oldWords,
                                   candidate: candidate.result, fromOriginal: candidate.fromOriginal) {
                return .success(plan)
            }
        }
        return .failure(.positionNotFound)
    }

    // MARK: - Internals

    private static func makePlan(doc: ReadingDocument, storedText: String, oldWords: [String],
                                 candidate: DocumentParser.ParseResult, fromOriginal: Bool) -> Plan? {
        let textChanged = candidate.text != storedText
        let newWords = textChanged ? TextTokenizer.tokenizeParagraphs(candidate.text).words : oldWords
        guard !newWords.isEmpty else { return nil }

        let map: (Int) -> Int?
        if textChanged {
            let mapper = PositionMapper(old: oldWords, new: newWords)
            map = { mapper.map($0) }
        } else {
            map = { $0 }
        }

        // The reading position must map, or the whole re-scan is refused.
        let oldIndex = min(max(doc.currentWordIndex, 0), max(oldWords.count - 1, 0))
        let newIndex: Int
        if doc.currentWordIndex <= 0 {
            newIndex = 0
        } else if doc.currentWordIndex >= oldWords.count - 1 {
            newIndex = newWords.count - 1   // finished stays finished
        } else if let mapped = map(oldIndex) {
            newIndex = mapped
        } else {
            return nil
        }

        let history: [PositionSnapshot] = doc.positionHistory.compactMap { snap in
            guard let idx = map(snap.wordIndex) else { return nil }
            return PositionSnapshot(id: snap.id, wordIndex: idx, date: snap.date, kind: snap.kind,
                                    sectionLabel: snap.sectionLabel, snippet: snap.snippet)
        }
        // Figures keep their already-extracted images; only indices move.
        let figures: [FigureAnnotation] = doc.figureAnnotations.compactMap { fig in
            guard let idx = map(fig.wordIndex) else { return nil }
            return FigureAnnotation(id: fig.id, wordIndex: idx, caption: fig.caption, imageFileName: fig.imageFileName)
        }

        let nav = candidate.navigationPoints
        let isNoOp = !textChanged && sameNavigation(nav, doc.navigationPoints)

        return Plan(
            documentId: doc.id,
            expectedWordIndex: doc.currentWordIndex,
            expectedTotalWords: doc.totalWords,
            newText: textChanged ? candidate.text : nil,
            navigationPoints: nav,
            figureAnnotations: figures,
            positionHistory: history,
            currentWordIndex: newIndex,
            totalWords: newWords.count,
            usedOriginalFile: fromOriginal,
            isNoOp: isNoOp,
            positionBefore: snippet(oldWords, at: oldIndex),
            positionAfter: snippet(newWords, at: newIndex)
        )
    }

    private static func parseOriginalFile(bookmark: Data?) -> DocumentParser.ParseResult? {
        guard let bookmark else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale) else { return nil }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return autoreleasepool { DocumentParser.parseWithNavigation(url: url) }
    }

    private static func sameNavigation(_ a: [NavigationPoint], _ b: [NavigationPoint]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy {
            $0.title == $1.title && $0.wordStartIndex == $1.wordStartIndex &&
            $0.wordEndIndex == $1.wordEndIndex && $0.type == $1.type && $0.level == $1.level
        }
    }

    static func snippet(_ words: [String], at index: Int, length: Int = 8) -> String {
        guard index >= 0, index < words.count else { return "" }
        return words[index..<min(words.count, index + length)].joined(separator: " ")
    }
}

/// Maps word indices from one tokenization of a book to another by matching
/// the words themselves.
///
/// Matching happens on "content words" (lowercased letters/digits only), so
/// punctuation-only tokens and spacing that differ between parser versions
/// don't matter. A sparse monotonic set of anchors (a 10-word run every ~800
/// words, found by its rarest word) predicts where any index should land; the
/// exact spot is then confirmed by finding the words at that index near the
/// prediction. Positions inside text that was removed at the very start
/// (Gutenberg header) map to the start, and inside removed text at the very
/// end (license) to the end. Anything else that can't be matched is nil.
struct PositionMapper {
    private let oldContent: [String]
    private let oldContentToken: [Int]   // content idx -> token idx
    private let oldTokenToContent: [Int] // token idx -> first content idx at/after it
    private let newContent: [String]
    private let newContentToken: [Int]
    private let newTokenCount: Int
    private let newPositions: [String: [Int]]
    private var anchors: [(old: Int, new: Int)] = []

    private static let anchorLength = 10
    private static let anchorStride = 800
    private static let localRadius = 4000

    init(old: [String], new: [String]) {
        (oldContent, oldContentToken, oldTokenToContent) = Self.contentWords(old)
        let newSplit = Self.contentWords(new)
        newContent = newSplit.0
        newContentToken = newSplit.1
        newTokenCount = new.count
        var positions: [String: [Int]] = [:]
        positions.reserveCapacity(newContent.count / 4)
        for (i, w) in newContent.enumerated() { positions[w, default: []].append(i) }
        newPositions = positions
        anchors = buildAnchors()
    }

    func map(_ oldTokenIndex: Int) -> Int? {
        guard newTokenCount > 0, !oldContent.isEmpty, !anchors.isEmpty else { return nil }
        guard oldTokenIndex >= 0, oldTokenIndex < oldTokenToContent.count else { return nil }
        let ci = oldTokenToContent[oldTokenIndex]
        if ci >= oldContent.count { return newTokenCount - 1 } // trailing punctuation

        let expected = predict(ci)
        for length in [10, 7, 5] {
            // Window starting at the position; near the end, one ending there.
            let start = min(ci, max(0, oldContent.count - length))
            guard start + length <= oldContent.count else { continue }
            if let found = find(start: start, length: length, near: expected - (ci - start),
                                radius: Self.localRadius) {
                return tokenIndex(forNewContent: found + (ci - start), oldContentIndex: ci, oldToken: oldTokenIndex)
            }
        }
        if expected < 0 { return 0 }
        if expected >= newContent.count { return newTokenCount - 1 }
        return nil
    }

    // MARK: - Private

    private static func normalize(_ word: String) -> String {
        // Compatibility-fold so a word matches across parser versions that
        // render super/subscripts differently ("memory²³" / "memory23", "CO₂" / "CO2").
        let folded = word.unicodeScalars.contains { $0.value > 0x7F }
            ? word.precomposedStringWithCompatibilityMapping : word
        return String(folded.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func contentWords(_ tokens: [String]) -> ([String], [Int], [Int]) {
        var content: [String] = []
        var contentToken: [Int] = []
        content.reserveCapacity(tokens.count)
        contentToken.reserveCapacity(tokens.count)
        var tokenToContent = [Int](repeating: 0, count: tokens.count)
        for (i, t) in tokens.enumerated() {
            tokenToContent[i] = content.count
            let n = normalize(t)
            if !n.isEmpty {
                content.append(n)
                contentToken.append(i)
            }
        }
        return (content, contentToken, tokenToContent)
    }

    private func buildAnchors() -> [(old: Int, new: Int)] {
        var result: [(old: Int, new: Int)] = []
        var globalAttempts = 0
        var consecutiveMisses = 0
        var a = 0
        while a + Self.anchorLength <= oldContent.count {
            let expected: Int
            let radius: Int
            if let last = result.last {
                expected = last.new + (a - last.old)
                // Lost track (a stretch that differs between versions):
                // look further afield every few misses, still nearest-first
                // and still required to move forward.
                if consecutiveMisses >= 3 && globalAttempts < 200 {
                    radius = Int.max / 4
                    globalAttempts += 1
                } else {
                    radius = Self.localRadius
                }
            } else {
                // Nothing located yet (e.g. a removed header): search anywhere,
                // but give up on global searches after a while.
                expected = a
                radius = globalAttempts < 40 ? Int.max / 4 : Self.localRadius
                globalAttempts += 1
            }
            if let found = find(start: a, length: Self.anchorLength, near: expected, radius: radius),
               found > (result.last?.new ?? -1) {
                result.append((a, found))
                consecutiveMisses = 0
            } else {
                consecutiveMisses += 1
            }
            a += Self.anchorStride
        }
        return result
    }

    /// Expected new content index for an old content index.
    private func predict(_ ci: Int) -> Int {
        var lo = 0, hi = anchors.count - 1, best = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if anchors[mid].old <= ci { best = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        let anchor = best >= 0 ? anchors[best] : anchors[0]
        return anchor.new + (ci - anchor.old)
    }

    /// Start (new content index) of the occurrence of
    /// oldContent[start..<start+length] nearest `expected`, within `radius`.
    private func find(start: Int, length: Int, near expected: Int, radius: Int) -> Int? {
        // Key on the rarest word in the window to keep candidate lists short.
        var keyOffset = -1
        var keyPositions: [Int] = []
        for o in 0..<length {
            guard let p = newPositions[oldContent[start + o]] else { return nil } // a word that doesn't exist
            if keyOffset < 0 || p.count < keyPositions.count {
                keyOffset = o
                keyPositions = p
            }
        }
        // Binary search the candidate nearest `expected`, then walk outward.
        let target = expected + keyOffset
        var lo = 0, hi = keyPositions.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keyPositions[mid] < target { lo = mid + 1 } else { hi = mid }
        }
        var left = lo - 1, right = lo
        while left >= 0 || right < keyPositions.count {
            let leftDist = left >= 0 ? target - keyPositions[left] : Int.max
            let rightDist = right < keyPositions.count ? keyPositions[right] - target : Int.max
            let useRight = rightDist <= leftDist
            let dist = useRight ? rightDist : leftDist
            if dist > radius { return nil }
            let candidateStart = (useRight ? keyPositions[right] : keyPositions[left]) - keyOffset
            if useRight { right += 1 } else { left -= 1 }
            if matches(start: start, length: length, at: candidateStart) { return candidateStart }
        }
        return nil
    }

    private func matches(start: Int, length: Int, at candidate: Int) -> Bool {
        guard candidate >= 0, candidate + length <= newContent.count else { return false }
        for o in 0..<length where oldContent[start + o] != newContent[candidate + o] {
            return false
        }
        return true
    }

    /// Converts a matched new content index back to a token index, keeping
    /// any punctuation-only tokens the old index sat on just before the word.
    private func tokenIndex(forNewContent cj: Int, oldContentIndex ci: Int, oldToken: Int) -> Int {
        let newToken = newContentToken[cj]
        let leadingPunct = oldContentToken[ci] - oldToken
        let floor = cj > 0 ? newContentToken[cj - 1] + 1 : 0
        return max(newToken - leadingPunct, floor)
    }
}
