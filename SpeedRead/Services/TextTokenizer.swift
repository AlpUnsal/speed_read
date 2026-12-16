import Foundation
import UIKit
import NaturalLanguage

// MARK: - Paragraph-Aware Tokenization Types

/// One paragraph's slice of the global word array, plus its display text.
struct ParagraphTokenization: Equatable {
    let paragraphText: String   // trimmed, single \n collapsed to spaces (display text)
    let wordStartIndex: Int     // offset into TokenizedDocument.words
    let wordCount: Int
    let isEmpty: Bool
}

/// Result of tokenizing a document paragraph-by-paragraph: the flat word array
/// (what RSVP plays) and the paragraph boundaries over it (what reading mode
/// renders). The words array is the concatenation of each paragraph's tokens,
/// so both views agree on word indices by construction.
struct TokenizedDocument {
    let words: [String]
    let paragraphs: [ParagraphTokenization]
}

struct TextTokenizer {

    // Shared text checker instance for performance (thread-safe according to Apple docs)
    private static let spellChecker = UITextChecker()

    /// Tokenize text into words for RSVP display
    static func tokenize(_ text: String, version: Int = currentVersion) -> [String] {
        tokenizeWithRanges(text, version: version).map(\.word)
    }

    /// Tokenizes a document paragraph-by-paragraph (split on "\n\n").
    /// Note: unlike whole-text tokenization, a hyphenated word split across a
    /// paragraph boundary is never merged — such splits were already blocked
    /// by empty components in the old whole-text path, so behavior matches.
    static func tokenizeParagraphs(_ text: String, version: Int = currentVersion) -> TokenizedDocument {
        let rawParagraphs = text.components(separatedBy: "\n\n")
        var words: [String] = []
        var paragraphs: [ParagraphTokenization] = []
        paragraphs.reserveCapacity(rawParagraphs.count)

        for para in rawParagraphs {
            guard let displayText = displayText(ofParagraph: para) else {
                paragraphs.append(ParagraphTokenization(
                    paragraphText: "",
                    wordStartIndex: words.count,
                    wordCount: 0,
                    isEmpty: true
                ))
                continue
            }
            let tokens = tokenize(displayText, version: version)
            paragraphs.append(ParagraphTokenization(
                paragraphText: displayText,
                wordStartIndex: words.count,
                wordCount: tokens.count,
                isEmpty: false
            ))
            words.append(contentsOf: tokens)
        }

        return TokenizedDocument(words: words, paragraphs: paragraphs)
    }

    /// A paragraph's display text, or nil when it's empty. Single \n inside
    /// a paragraph is source formatting (e.g. <br/>), not a paragraph break —
    /// collapse for display, then tokenize the display text itself so tokens
    /// and rendered text always align.
    private static func displayText(ofParagraph para: String) -> String? {
        let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
    }

    /// For a book tokenized by an older version: where each old word index
    /// lands in the current tokenization (`map[old] = new`), plus the new
    /// word count. Exact — both tokenizations run over the same paragraph
    /// text, and an old word maps to the new word that covers its first
    /// character (". . ." merged into "waited..." maps to "waited...").
    static func indexMap(for text: String, fromVersion: Int) -> (map: [Int], newCount: Int) {
        var map: [Int] = []
        var newCount = 0
        for para in text.components(separatedBy: "\n\n") {
            guard let display = displayText(ofParagraph: para) else { continue }
            let old = tokenizeWithRanges(display, version: fromVersion)
            let new = tokenizeWithRanges(display)
            var j = 0
            for o in old {
                // Anchor on the word's first letter/digit, so "..about" maps
                // to "about", not to the word its dots moved onto.
                let anchor = display[o.range].firstIndex { $0.isLetter || $0.isNumber } ?? o.range.lowerBound
                while j + 1 < new.count && new[j].range.upperBound <= anchor { j += 1 }
                map.append(newCount + min(j, max(new.count - 1, 0)))
            }
            newCount += new.count
        }
        return (map, newCount)
    }

    /// Tokenization rules version. Word indices stored with a book (position,
    /// chapters, history, figures) are only valid for the version they were
    /// made with — bump this whenever a change can alter the word count, and
    /// `LibraryManager.migrateTokenization` re-maps existing books.
    /// 1: original rules. 2: ellipses are one unit attached to their word.
    /// 3: a paragraph of symbols only (a scene break) is one word.
    static let currentVersion = 3

    /// Same tokenization as `tokenize(_:)`, but each token carries its source
    /// range within `text` — used for word hit-testing in reading mode.
    /// Tokens from a hyphenation merge span both source fragments.
    /// `version` exists only so stored indices from older versions can be
    /// re-mapped; everything else uses the current rules.
    static func tokenizeWithRanges(_ text: String, version: Int = currentVersion) -> [(word: String, range: Range<String.Index>)] {
        let legacy = version < 2
        // Scan whitespace-separated components with their source ranges.
        // `adjacentToNext` marks pairs separated by exactly one whitespace
        // character — the only case where the hyphenation merge may fire
        // (wider gaps produced empty components that blocked the merge in the
        // historical components(separatedBy:)-based implementation).
        // `breakAfter` marks a paragraph break ("\n\n") in the gap, so
        // whole-text tokenization never joins across paragraphs (keeps
        // counts equal to `tokenizeParagraphs`).
        var components: [(text: String, range: Range<String.Index>, adjacentToNext: Bool, breakAfter: Bool)] = []
        var i = text.startIndex
        while i < text.endIndex {
            if isWhitespace(text[i]) {
                i = text.index(after: i)
                continue
            }
            var j = i
            while j < text.endIndex && !isWhitespace(text[j]) {
                j = text.index(after: j)
            }
            var k = j
            var separatorCount = 0
            var newlines = 0
            var paragraphBreak = false
            while k < text.endIndex && isWhitespace(text[k]) {
                separatorCount += 1
                if text[k] == "\n" {
                    newlines += 1
                    if newlines >= 2 { paragraphBreak = true }
                } else {
                    newlines = 0
                }
                k = text.index(after: k)
            }
            components.append((String(text[i..<j]), i..<j, separatorCount == 1, paragraphBreak))
            i = k
        }

        var result: [(word: String, range: Range<String.Index>)] = []
        // Ellipsis-only pieces ("...", ". . .", "…") never show as a word of
        // their own: they join the word before (same paragraph), or — at the
        // start of a paragraph — the word after.
        var pending: (word: String, range: Range<String.Index>)?
        var joinable = false   // result.last is in the current paragraph
        func emit(_ word: String, _ range: Range<String.Index>) {
            if legacy {
                result.append((word, range))
                return
            }
            var word = word
            var range = range
            if isTrailingMaterial(word) {
                if joinable, let last = result.last,
                   !isDotMaterial(word) || last.word.contains(where: { $0.isLetter || $0.isNumber }) {
                    // "waited" + ". . ." → "waited...", "Bon…" + "»" → "Bon…»"
                    result[result.count - 1] = (last.word + word, last.range.lowerBound..<range.upperBound)
                    return
                }
                if !joinable {
                    // Paragraph start: joins the next word ("...and").
                    pending = pending.map { ($0.word + word, $0.range.lowerBound..<range.upperBound) } ?? (word, range)
                    return
                }
                // After a symbol ("+ ⋯ +"): stays its own token.
            } else if isOpeningMaterial(word) {
                // A lone "«", "“" or "(" joins the next word.
                pending = pending.map { ($0.word + word, $0.range.lowerBound..<range.upperBound) } ?? (word, range)
                return
            } else if joinable, pending == nil, let last = result.last,
                      last.word.contains(where: { $0.isLetter || $0.isNumber }),
                      let cut = leadingEllipsisLength(word) {
                // Mid-paragraph leading ellipsis ("[inaudible] ...was"): the
                // pause belongs before the word, so the dots join the word before.
                let head = String(word.prefix(cut))
                let splitAt = text.index(range.lowerBound, offsetBy: cut, limitedBy: range.upperBound) ?? range.upperBound
                result[result.count - 1] = (last.word + head, last.range.lowerBound..<splitAt)
                word = String(word.dropFirst(cut))
                range = splitAt..<range.upperBound
            }
            if let p = pending {
                result.append((p.word + word, p.range.lowerBound..<range.upperBound))
                pending = nil
            } else {
                result.append((word, range))
            }
            joinable = true
        }
        var paragraphStart = 0
        func endParagraph() {
            guard !legacy else { return }
            if let p = pending { result.append(p); pending = nil }
            joinable = false
            // v3: a paragraph of symbols only is a scene break ("* * *",
            // "· · ·", "— — —"): one word, not a string of lone symbols.
            if version >= 3, result.count - paragraphStart >= 2,
               result[paragraphStart...].allSatisfy({ isSymbolsOnly($0.word) }) {
                let merged = result[paragraphStart...].map(\.word).joined()
                let range = result[paragraphStart].range.lowerBound..<result[result.count - 1].range.upperBound
                result.removeSubrange(paragraphStart...)
                result.append((merged, range))
            }
            paragraphStart = result.count
        }
        let split: (String) -> [(String, Range<Int>)] = legacy ? legacySplitOnPunctuationWithOffsets : splitOnPunctuationWithOffsets
        var idx = 0

        while idx < components.count {
            let component = components[idx]

            // Check for line-break hyphenation (e.g. from PDFs or copy-pasted text)
            if component.text.hasSuffix("-"), component.adjacentToNext, idx + 1 < components.count {
                let next = components[idx + 1]
                let firstPart = String(component.text.dropLast())

                // Extract just the letters to form a clean word for dictionary checking
                let firstLetters = firstPart.components(separatedBy: CharacterSet.letters.inverted).joined()
                let secondLetters = next.text.components(separatedBy: CharacterSet.letters.inverted).joined()
                let combinedWord = firstLetters + secondLetters

                if !combinedWord.isEmpty {
                    let range = NSRange(location: 0, length: combinedWord.utf16.count)
                    let misspelledRange = spellChecker.rangeOfMisspelledWord(in: combinedWord, range: range, startingAt: 0, wrap: false, language: "en_US")

                    // If it's a valid dictionary word without hyphens, merge the two components
                    if misspelledRange.location == NSNotFound {
                        let merged = firstPart + next.text
                        // Offsets inside a synthesized merged string can't map back
                        // to the source — every part gets the full union range.
                        let unionRange = component.range.lowerBound..<next.range.upperBound
                        for (part, _) in split(merged) {
                            emit(part, unionRange)
                        }
                        if next.breakAfter { endParagraph() }
                        idx += 2
                        continue
                    }
                }
            }

            // Normal tokenization (either no hyphen or not a valid merged word)
            // Split on em dashes, en dashes, and slashes (but NOT hyphens)
            // This keeps genuine compound words like "well-known" separate
            for (part, charRange) in split(component.text) {
                let lower = text.index(component.range.lowerBound, offsetBy: charRange.lowerBound)
                let upper = text.index(component.range.lowerBound, offsetBy: charRange.upperBound)
                emit(part, lower..<upper)
            }
            if component.breakAfter { endParagraph() }
            idx += 1
        }
        endParagraph()

        if legacy { return result }
        // Leader dots / very long runs ("Contents ........ 5") show as a
        // plain ellipsis instead of a wall of dots.
        return result.map { token in
            guard token.word.count >= 5, token.word.contains(where: { dotScalars.contains($0.unicodeScalars.first!) }) else { return token }
            return (collapseLongDotRuns(token.word), token.range)
        }
    }

    /// A Character counts as whitespace when all its scalars are in
    /// .whitespacesAndNewlines — mirrors components(separatedBy:) for real text.
    private static func isWhitespace(_ char: Character) -> Bool {
        char.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    /// True when `word` has no letters or digits at all ("***", "·", "—").
    static func isSymbolsOnly(_ word: String) -> Bool {
        !word.isEmpty && !word.contains { $0.isLetter || $0.isNumber }
    }

    /// A paragraph with no letters or digits ("* * *", ". . .", "§") is a
    /// scene break: the reader marks it and lets time pass. Decided by
    /// paragraph, never by word, so a lone "--" or "?!" inside a sentence
    /// is never mistaken for one. An ellipsis always touches a word, so it
    /// never makes a paragraph on its own.
    static func isSceneBreak(paragraph text: String) -> Bool {
        isSymbolsOnly(text.filter { !$0.isWhitespace })
    }

    // MARK: - Ellipses

    /// Characters that make up an ellipsis: the period, one-dot leader (PDF
    /// text often builds "․․․" from it), fullwidth full stop, and the single-
    /// character ellipses (…, ⋯, ‥, vertical ︙).
    private static let dotScalars: Set<Unicode.Scalar> = [".", "\u{2024}", "\u{FF0E}", "\u{2026}", "\u{22EF}", "\u{2025}", "\u{FE19}"]
    /// Single characters that are an ellipsis on their own.
    private static let ellipsisScalars: Set<Unicode.Scalar> = ["\u{2026}", "\u{22EF}", "\u{2025}", "\u{FE19}"]
    /// Invisible characters that can sit between the dots of an ellipsis
    /// (zero-width space/joiners, word joiner, BOM).
    private static let invisibleScalars: Set<Unicode.Scalar> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"]
    /// What may follow an ellipsis and still belong to it: closing quotes and
    /// brackets, and ?!,;: ("Well…”", "…?", "wait...,").
    private static let ellipsisTrailers = CharacterSet(charactersIn: "\"\u{201D}\u{2019}'\u{00BB}\u{203A})]}?!,;:")
    /// What starts a new word right after an ellipsis inside one chunk
    /// ("one...two", "said…“Go").
    private static let wordOpeners = CharacterSet(charactersIn: "\u{201C}\u{2018}\u{00AB}\u{201E}([{")

    /// A dot-like character, possibly carrying invisible joiners.
    private static func isDot(_ c: Character) -> Bool {
        var scalars = c.unicodeScalars.makeIterator()
        guard let first = scalars.next(), dotScalars.contains(first) else { return false }
        while let s = scalars.next() { if !invisibleScalars.contains(s) { return false } }
        return true
    }

    private static func isInvisible(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { invisibleScalars.contains($0) }
    }

    private static func isEllipsisChar(_ c: Character) -> Bool {
        c.unicodeScalars.contains { ellipsisScalars.contains($0) }
    }

    private static func isTrailer(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { ellipsisTrailers.contains($0) }
    }

    /// Footnote markers that stay on the word before them ("ended…¹").
    private static let footnoteMarks = CharacterSet(charactersIn: "\u{00B9}\u{00B2}\u{00B3}\u{2070}\u{2074}\u{2075}\u{2076}\u{2077}\u{2078}\u{2079}*\u{2020}\u{2021}")
    /// Quotes that open in English but close in German („…“) — after an
    /// ellipsis they count as closing unless a word follows right away.
    private static let ambiguousQuotes = CharacterSet(charactersIn: "\u{201C}\u{2018}")
    /// Pieces made only of these join the word after them («, “, (, ¿).
    private static let openingMarks = CharacterSet(charactersIn: "\u{201C}\u{2018}\u{00AB}\u{201E}\u{2039}([{\u{00BF}\u{00A1}")
    /// Dot-like characters that only ever mark a pause when repeated at the
    /// end of a word ("then···", "そうですね・・・", "待って。。。"); never split on.
    private static let pauseOnlyDotScalars: Set<Unicode.Scalar> = ["\u{00B7}", "\u{2027}", "\u{30FB}", "\u{3002}", "\u{FF65}"]

    /// Unambiguous closing marks (straight quotes can open too).
    private static let closingMarks = CharacterSet(charactersIn: "\u{201D}\u{2019}\u{00BB}\u{203A})]}")

    /// Pieces that belong to the word before them: dots (". . .", "…”"), or
    /// a closing quote/bracket with trailing punctuation ("»,", "”"). Lone
    /// "???" or "!!!" stay words of their own.
    static func isTrailingMaterial(_ piece: String) -> Bool {
        if isDotMaterial(piece) { return true }
        guard let first = piece.unicodeScalars.first, closingMarks.contains(first) else { return false }
        return piece.allSatisfy { isTrailer($0) || isInvisible($0) || isDot($0) || $0.unicodeScalars.allSatisfy { closingMarks.contains($0) } }
    }

    private static func isOpeningMaterial(_ piece: String) -> Bool {
        !piece.isEmpty && piece.unicodeScalars.allSatisfy { openingMarks.contains($0) || invisibleScalars.contains($0) }
    }

    /// Length of a leading ellipsis ("...was", "…and") when a word follows it.
    private static func leadingEllipsisLength(_ word: String) -> Int? {
        let chars = Array(word)
        var i = 0
        var dots = 0
        var hasEllipsisChar = false
        while i < chars.count, isDot(chars[i]) || isInvisible(chars[i]) {
            if isDot(chars[i]) { dots += 1 }
            if isEllipsisChar(chars[i]) { hasEllipsisChar = true }
            i += 1
        }
        guard dots >= 2 || hasEllipsisChar, i < chars.count else { return nil }
        let next = chars[i]
        guard next.isLetter || next.isNumber || next.unicodeScalars.allSatisfy({ openingMarks.contains($0) }) else { return nil }
        return i
    }

    /// True for pieces that are only dots (plus trailing quotes/brackets or
    /// ?!,;:) — "...", ".", "…”", ". " parts of a spaced ". . ." — which
    /// should never be shown as a word of their own.
    static func isDotMaterial(_ piece: String) -> Bool {
        var chars = Array(piece)
        while let last = chars.last, isTrailer(last) || isInvisible(last) { chars.removeLast() }
        var sawDot = false
        for c in chars {
            if isDot(c) { sawDot = true } else if !isInvisible(c) { return false }
        }
        return sawDot
    }

    /// True when the word ends in an ellipsis ("waited...", "Well…”",
    /// "U.S....", "what...?"). A single period is not an ellipsis.
    static func endsWithEllipsis(_ word: String) -> Bool {
        var chars = Array(word)
        while let last = chars.last, isTrailer(last) || isInvisible(last) { chars.removeLast() }
        var dots = 0
        while let last = chars.last, isDot(last) || isInvisible(last) {
            if isEllipsisChar(last) { return true }
            if isDot(last) { dots += 1 }
            chars.removeLast()
        }
        if dots >= 2 { return true }
        guard dots == 0 else { return false }
        var others = 0
        while let last = chars.last, last.unicodeScalars.count == 1,
              pauseOnlyDotScalars.contains(last.unicodeScalars.first!) {
            others += 1
            chars.removeLast()
        }
        return others >= 2
    }

    /// Runs of five or more dots (table-of-contents leaders, "......")
    /// collapse to a plain "...".
    private static func collapseLongDotRuns(_ word: String) -> String {
        var out = ""
        var run = ""
        var runDots = 0
        func flush() {
            out += runDots >= 5 ? "..." : run
            run = ""; runDots = 0
        }
        for c in word {
            if isDot(c) && !isEllipsisChar(c) {
                run.append(c); runDots += 1
            } else {
                flush()
                out.append(c)
            }
        }
        flush()
        return out
    }

    /// Split a word on specific separators (em dash, en dash, double hyphen, ellipses)
    /// Attaches the separator to the PRECEDING word.
    /// Keeps slashes combined (does not split).
    /// Each part carries its character-offset range within `text`.
    ///
    /// An ellipsis is any run of 2+ dots or an ellipsis character (…, ⋯, ‥),
    /// invisible joiners allowed between the dots. It stays with the word
    /// before it, together with any closing quotes/brackets or ?!,;: right
    /// after it, and only ends the word when a new word starts right after
    /// ("one...two" → "one...", "two"). Never split: a leading ellipsis
    /// ("...and"), numbers on both sides ("1...5"), or a two-dot run between
    /// letters ("a..b" in paths).
    private static func splitOnPunctuationWithOffsets(_ text: String) -> [(String, Range<Int>)] {
        if text.count < 2 {
            return text.isEmpty ? [] : [(text, 0..<text.count)]
        }

        var result: [(String, Range<Int>)] = []
        var currentToken = ""
        var tokenStart = 0
        let chars = Array(text)
        var i = 0

        func cut(at end: Int) {
            result.append((currentToken, tokenStart..<end))
            currentToken = ""
            tokenStart = end
        }

        while i < chars.count {
            let char = chars[i]

            // Double hyphen "--"
            if char == "-" && i + 1 < chars.count && chars[i+1] == "-" {
                currentToken.append("--")
                cut(at: i + 2)
                i += 2
                continue
            }

            // Em dash (—), en dash (–)
            if char == "\u{2014}" || char == "\u{2013}" {
                currentToken.append(char)
                cut(at: i + 1)
                i += 1
                continue
            }

            // Dot runs
            if isDot(char) {
                var j = i
                var dots = 0
                var hasEllipsisChar = false
                while j < chars.count {
                    if isDot(chars[j]) {
                        dots += 1
                        if isEllipsisChar(chars[j]) { hasEllipsisChar = true }
                        j += 1
                    } else if isInvisible(chars[j]), j + 1 < chars.count, isDot(chars[j + 1]) {
                        j += 1
                    } else {
                        break
                    }
                }
                guard dots >= 2 || hasEllipsisChar else {
                    currentToken.append(char)   // a plain period
                    i += 1
                    continue
                }
                let before: Character? = i > 0 ? chars[i - 1] : nil
                // The ellipsis ends a word only when it follows one — not
                // after "(" or "/" ("fn(...args)", "/docs/.../setup").
                let followsWord = currentToken.contains { $0.isLetter || $0.isNumber }
                    && before.map { $0.isLetter || $0.isNumber || isTrailer($0) || $0.unicodeScalars.allSatisfy { footnoteMarks.contains($0) } } ?? false
                currentToken.append(contentsOf: chars[i..<j])
                i = j
                while i < chars.count {
                    let c = chars[i]
                    let isFootnote = c.unicodeScalars.allSatisfy { footnoteMarks.contains($0) }
                    let closesQuote = c.unicodeScalars.allSatisfy { ambiguousQuotes.contains($0) }
                        && !(i + 1 < chars.count && (chars[i + 1].isLetter || chars[i + 1].isNumber))
                    guard isTrailer(c) || isInvisible(c) || isFootnote || closesQuote else { break }
                    currentToken.append(c)
                    i += 1
                }
                guard followsWord, i < chars.count else { continue }
                let next = chars[i]
                let startsWord = next.isLetter || next.isNumber
                    || next.unicodeScalars.allSatisfy { wordOpeners.contains($0) }
                    || (next.unicodeScalars.first?.properties.isEmojiPresentation ?? false)
                let numberRange = (before?.isNumber ?? false) && next.isNumber
                let shortRun = dots < 3 && !hasEllipsisChar && i == j   // "a..b"
                if startsWord && !numberRange && !shortRun {
                    cut(at: i)
                }
                continue
            }

            currentToken.append(char)
            i += 1
        }

        if !currentToken.isEmpty {
            result.append((currentToken, tokenStart..<chars.count))
        }
        return result.filter { !$0.0.isEmpty }
    }

    /// Version-1 splitting, kept verbatim so indices stored by older builds
    /// can be re-mapped. Do not change.
    private static func legacySplitOnPunctuationWithOffsets(_ text: String) -> [(String, Range<Int>)] {
        // If text is short, quick check to avoid processing
        if text.count < 2 {
            return text.isEmpty ? [] : [(text, 0..<text.count)]
        }

        var result: [(String, Range<Int>)] = []
        var currentToken = ""
        var tokenStart = 0

        // We'll advance through the string character by character (or lookahead)
        let chars = Array(text)
        var i = 0

        while i < chars.count {
            let char = chars[i]

            // Check for multi-char separators first

            // 1. Double Hyphen "--"
            if char == "-" && i + 1 < chars.count && chars[i+1] == "-" {
                currentToken.append("--")
                result.append((currentToken, tokenStart..<(i + 2)))
                currentToken = ""
                tokenStart = i + 2
                i += 2
                continue
            }

            // 2. Ellipsis "..." (3 dots)
            if char == "." && i + 2 < chars.count && chars[i+1] == "." && chars[i+2] == "." {
                currentToken.append("...")
                result.append((currentToken, tokenStart..<(i + 3)))
                currentToken = ""
                tokenStart = i + 3
                i += 3
                continue
            }

            // 3. Single-char separators: Em dash (—), En dash (–), Ellipsis char (…)
            if char == "\u{2014}" || char == "\u{2013}" || char == "\u{2026}" { // \u{2026} is …
                currentToken.append(char)
                result.append((currentToken, tokenStart..<(i + 1)))
                currentToken = ""
                tokenStart = i + 1
                i += 1
                continue
            }

            // Regular character (including /)
            currentToken.append(char)
            i += 1
        }

        // Append any remaining text
        if !currentToken.isEmpty {
            result.append((currentToken, tokenStart..<chars.count))
        }

        // Filter out empty strings just in case logic produced them
        return result.filter { !$0.0.isEmpty }
    }
    
    /// Calculate total display time in milliseconds for a word, including punctuation pauses.
    /// Uses absolute minimum floors so pauses remain perceptible even at high WPM.
    /// At 300 WPM the feel is identical to the old multiplier approach.
    /// At 600-800+ WPM the floors kick in, guaranteeing a noticeable pause.
    static func pauseDelay(for word: String, wpm: Double = 300) -> Double {
        let base = 60000.0 / wpm
        // A trailing citation marker ("again.”⁹") must not hide the period.
        let word = RaisedText.displayed(word, showMarkers: false)

        let meaningfulChar = lastMeaningfulCharacter(of: word)

        // Extra ms to add, with a guaranteed minimum floor
        var extraMs: Double = 0

        if endsWithEllipsis(word) {
            // Trailing off: the longest punctuation pause, at least 300ms.
            // (Scene breaks are timed by the reader, which knows paragraphs.)
            extraMs = max(300, base * 1.25)
        } else if let char = meaningfulChar {
            switch char {
            case ".", "!", "?":
                // Sentence end: at least 170ms extra
                extraMs = max(170, base * 0.65)
            case ",", ";", ":":
                // Comma pause: at least 110ms extra
                extraMs = max(110, base * 0.50)
            case "—", "–":
                // Em/en dash: at least 135ms extra
                extraMs = max(135, base * 0.55)
            default:
                if word.contains("/") {
                    extraMs = max(110, base * 0.50)
                }
            }
        } else if word.contains("/") {
            extraMs = max(80, base * 0.50)
        }

        return base + extraMs
    }

    // Characters that might mask the actual punctuation at the end of a word
    private static let wordClosingPunctuation = CharacterSet(charactersIn: "\"\u{201D}\u{2019}'\u{0027})]}\u{201C}\u{2018}")

    /// Last character of `word` that isn't a closing quote/bracket.
    private static func lastMeaningfulCharacter(of word: String) -> Character? {
        for char in word.reversed() {
            if let scalar = char.unicodeScalars.first, !wordClosingPunctuation.contains(scalar),
               !trailingNoteMarks.contains(scalar) {
                return char
            }
        }
        return nil
    }

    /// Superscript note numbers after the punctuation ("end.¹²", "said.”*")
    /// don't change how the word ends.
    private static let trailingNoteMarks = CharacterSet(charactersIn: "⁰¹²³⁴⁵⁶⁷⁸⁹⁻*†‡§\u{2063}")

    /// True when the word ends a sentence — ., ! or ?, possibly wrapped in
    /// closing quotes/brackets (e.g. `dog."` or `there!)`).
    static func endsSentence(_ word: String) -> Bool {
        switch lastMeaningfulCharacter(of: RaisedText.displayed(word, showMarkers: false)) {
        case ".", "!", "?", "\u{2026}": return true
        default: return false
        }
    }

    // MARK: - Dialogue Detection

    private static let openingQuotes: Set<Character> = ["\u{201C}", "\u{2018}", "\"", "\u{00AB}"]  // " ' " «
    private static let closingQuotes: Set<Character> = ["\u{201D}", "\u{2019}", "\"", "\u{00BB}"]  // " ' " »

    /// Returns true if the word starts with an opening quote character
    static func startsWithOpeningQuote(_ word: String) -> Bool {
        guard let first = word.first else { return false }
        return openingQuotes.contains(first)
    }

    /// Returns true if the word contains a closing quote (possibly followed by punctuation like ." or ,"")
    static func containsClosingQuote(_ word: String) -> Bool {
        let trailingPunctuation: Set<Character> = [".", ",", "?", "!", ";", ":"]

        // Check characters from the end, skipping trailing punctuation
        for char in word.reversed() {
            if trailingPunctuation.contains(char) {
                continue
            }
            return closingQuotes.contains(char)
        }
        return false
    }

    /// Returns true if the word contains an opening quote character anywhere
    static func containsOpeningQuote(_ word: String) -> Bool {
        return word.contains(where: { openingQuotes.contains($0) })
    }

    /// Reconstructs dialogue state at an arbitrary position — the live state
    /// is a running toggle, so loads and jumps must derive it by scanning
    /// back to the most recent quote-bearing word. Per-word precedence
    /// (closing wins) mirrors updateDialogueState exactly, so ambiguous
    /// straight quotes resolve the same way playback would have.
    static func dialogueState(at index: Int, in words: [String]) -> Bool {
        guard !words.isEmpty else { return false }
        let clamped = max(0, min(index, words.count - 1))
        // Dialogue spans are short; a capped lookback keeps quote-free books
        // from scanning to the start on every jump. Default: not in dialogue.
        let lookbackFloor = max(0, clamped - 3000)
        var i = clamped
        while i >= lookbackFloor {
            let word = words[i]
            if containsClosingQuote(word) { return false }
            if containsOpeningQuote(word) { return true }
            i -= 1
        }
        return false
    }

    /// Calculate extra pause in milliseconds for dialogue transitions.
    /// Returns additional ms to add when the current word closes a quote
    /// and the next word opens a new one (speaker change).
    static func dialogueTransitionDelay(currentWord: String, nextWord: String?, wpm: Double) -> Double {
        guard let next = nextWord else { return 0 }

        let currentClosesQuote = containsClosingQuote(currentWord)
        let nextOpensQuote = startsWithOpeningQuote(next)

        if currentClosesQuote && nextOpensQuote {
            let base = 60000.0 / wpm
            return max(220, base * 0.8)
        }

        return 0
    }

    // MARK: - Smart Pacing (rarity + length pauses)

    /// Dictionary verdicts keyed by normalized word, valid for one spell-check
    /// language at a time (cleared on switch — one document plays at once).
    /// Main-thread only: rarity checks happen exclusively from playback
    /// scheduling.
    private static var rarityCache: [String: Bool] = [:]
    private static var rarityCacheLanguage: String = ""

    /// Dominant language of a document (BCP-47 code like "en", "tr"),
    /// detected from a prefix sample. Nil when detection fails.
    static func detectLanguage(of text: String) -> String? {
        let sample = String(text.prefix(2000))
        guard !sample.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        return recognizer.dominantLanguage?.rawValue
    }

    /// The device spell-check dictionary matching a detected language code
    /// ("tr" → "tr_TR"), or nil when the device has none — callers should
    /// disable rarity pauses rather than check against the wrong dictionary.
    static func spellCheckLanguage(matching code: String?) -> String? {
        guard let code = code else { return nil }
        let available = UITextChecker.availableLanguages
        if available.contains(code) { return code }
        return available.first { $0.hasPrefix(code + "_") || $0.hasPrefix(code + "-") }
    }

    /// Reduces a display token to a lookup key for rarity checks. Nil for
    /// tokens that should never earn a rarity pause: numbers, single
    /// letters, pure punctuation. Locale-aware lowercasing matters for
    /// languages like Turkish (dotted/dotless i).
    static func rarityKey(for word: String, languageCode: String?) -> String? {
        let code = languageCode ?? "en"
        var w = word.lowercased(with: Locale(identifier: code))
        while let first = w.first, !first.isLetter { w.removeFirst() }
        while let last = w.last, !last.isLetter { w.removeLast() }
        if code.hasPrefix("en"),
           w.hasSuffix("'s") || w.hasSuffix("\u{2019}s") { w = String(w.dropLast(2)) }
        guard w.count >= 2, !w.contains(where: { $0.isNumber }) else { return nil }
        return w
    }

    /// Bundled English word-frequency table: lowercase word → Zipf score
    /// quantized as round(zipf * 20). Loaded once, off-main; nil until then.
    /// Read/written on the main thread only (like rarityCache).
    private static var zipfTable: [String: UInt8]?
    private static var zipfTableLoadStarted = false

    /// Kicks off the one-time background load of the Zipf table. Playback
    /// falls back to the binary dictionary signal until it lands, so there
    /// is no cold-start gap — just Phase-1 behavior for the first moments.
    static func prepareZipfTable() {
        guard !zipfTableLoadStarted else { return }
        zipfTableLoadStarted = true
        DispatchQueue.global(qos: .utility).async {
            guard let url = Bundle.main.url(forResource: "en_zipf", withExtension: "txt"),
                  let raw = try? String(contentsOf: url, encoding: .utf8) else { return }
            var table = [String: UInt8](minimumCapacity: 60_000)
            for line in raw.split(separator: "\n") {
                guard let tab = line.firstIndex(of: "\t"),
                      let score = UInt8(line[line.index(after: tab)...]) else { continue }
                table[String(line[..<tab])] = score
            }
            DispatchQueue.main.async { zipfTable = table }
        }
    }

    /// Graded difficulty weight 0–1 for English words. Zipf ≥ 4.0 (roughly
    /// the top 7k words) never earns a rarity pause; 4.0→2.5 ramps linearly
    /// to full weight. Words below the table's floor fall back to the
    /// system dictionary: present → 0.85 (rare-but-valid, "tenebrous"),
    /// absent → 1.0 (invented names, "Raskolnikov"). Nil until the table
    /// has loaded — callers should use the binary signal meanwhile.
    static func gradedRarityWeight(_ key: String, language: String) -> Double? {
        guard let table = zipfTable else { return nil }
        if let score = table[key] {
            let zipf = Double(score) / 20.0
            if zipf >= 4.0 { return 0 }
            if zipf <= 2.5 { return 1.0 }
            return (4.0 - zipf) / 1.5
        }
        return isRareWord(key, language: language) ? 1.0 : 0.85
    }

    /// True when the word is absent from the system dictionary — a cheap
    /// proxy for rare/unfamiliar (invented names, jargon, foreign words).
    /// The capitalized form is checked too because the dictionary stores
    /// proper nouns capitalized ("July", "Gatsby" pass; "Raskolnikov" fails).
    static func isRareWord(_ key: String, language: String) -> Bool {
        if language != rarityCacheLanguage {
            rarityCache = [:]
            rarityCacheLanguage = language
        }
        if let cached = rarityCache[key] { return cached }
        func inDictionary(_ s: String) -> Bool {
            let range = NSRange(location: 0, length: s.utf16.count)
            return spellChecker.rangeOfMisspelledWord(
                in: s, range: range, startingAt: 0, wrap: false, language: language
            ).location == NSNotFound
        }
        let capitalized = key.capitalized(with: Locale(identifier: language))
        let rare = !inDictionary(key) && !inDictionary(capitalized)
        rarityCache[key] = rare
        return rare
    }

    /// Extra display time for long words — fixation time grows with word
    /// length, and fixed-interval RSVP feels most rushed exactly there.
    /// Language-agnostic. Zero below 8 letters, full weight at 13+.
    static func lengthDelay(for word: String, wpm: Double) -> Double {
        let letters = word.filter(\.isLetter).count
        guard letters >= 8 else { return 0 }
        let weight = min(1.0, Double(letters - 7) / 6.0)
        let base = 60000.0 / wpm
        return min(60, max(30, base * 0.25)) * weight
    }

    /// Extra display time for a rare word, fading as the reader keeps
    /// encountering it in the current document. Capped below the comma
    /// pause so pacing stays subtle rather than stuttery.
    static func rarityDelay(wpm: Double, seenCount: Int) -> Double {
        let familiarity: Double
        switch seenCount {
        case 0...1: familiarity = 1.0
        case 2:     familiarity = 0.6
        case 3:     familiarity = 0.35
        case 4...5: familiarity = 0.15
        default:    return 0
        }
        let base = 60000.0 / wpm
        return min(140, max(60, base * 0.5)) * familiarity
    }
}
