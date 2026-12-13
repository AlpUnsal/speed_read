import Foundation

/// Superscripts and subscripts from source formatting: PDF baseline offsets,
/// EPUB/HTML `<sup>`/`<sub>`, Word `vertAlign`. Before this, every parser
/// flattened them into the neighbouring word ("memory2,3.", "CO2", "mc2").
///
/// Parsers hand each raised/lowered run to `render`. It comes back as real
/// Unicode super/subscript characters glued to its word ("CO₂", "mc²",
/// "Ca²⁺"). Citation and footnote markers ("memory<sup>2,3</sup>") are also
/// wrapped in a pair of U+2063 INVISIBLE SEPARATOR, so the reader can hide
/// them (the default) or show them — the marker stays inside its token
/// either way, so hiding never changes word indices.
///
/// Markers are only kept when the document shows evidence of notes (a
/// References/Notes section, EPUB note links, Word footnotes, footnote labels
/// in a PDF). Without that evidence they're unwrapped into plain superscripts:
/// nothing that might be real content is ever hidden.
enum RaisedText {

    static let mark: Character = "\u{2063}"
    static let markString = "\u{2063}"

    enum Kind { case superscript, `subscript` }

    struct Rendered {
        let text: String
        /// Remove whitespace (not newlines) before `text` so it sticks to its word.
        let glue: Bool
        /// A footnote label at the start of a line (PDF) or a note link —
        /// evidence that the document has notes.
        let isNoteEvidence: Bool
        /// Nothing to stick to on the left (a label at the start of a line):
        /// drop the whitespace AFTER it instead, so it never becomes a word of
        /// its own (which would show as an empty flash when hidden).
        var glueNext: Bool = false
    }

    // MARK: - Rendering (parsers)

    /// - raw: the raised/lowered run's text.
    /// - before: text emitted so far on this line/paragraph (only the tail is used).
    /// - isNoteLink: the source marks it as a link to a note (EPUB noteref, Word footnote).
    static func render(_ raw: String, kind: Kind, before: String, isNoteLink: Bool = false) -> Rendered {
        let content = String(raw.filter { !$0.isWhitespace })
        guard !content.isEmpty else { return Rendered(text: raw, glue: false, isNoteEvidence: false) }

        let tailIndex = before.lastIndex { !$0.isWhitespace }
        let tail = tailIndex.map { before[$0] }
        let prevWord: Substring = {
            guard let tailIndex else { return "" }
            let start = before[..<tailIndex].lastIndex { $0.isWhitespace }.map { before.index(after: $0) } ?? before.startIndex
            return before[start...tailIndex]
        }()

        switch kind {
        case .`subscript`:
            if let s = mapped(content, subscripts) { return Rendered(text: s, glue: true, isNoteEvidence: false) }
            return Rendered(text: content, glue: true, isNoteEvidence: false)

        case .superscript:
            // Ordinals: 1st, 2nd, 1er, 2e — plain letters read best.
            if let tail, tail.isNumber, ordinalSuffixes.contains(content.lowercased()) {
                return Rendered(text: content, glue: true, isNoteEvidence: false)
            }
            // Degree sign set as a raised ring or "o" ("37 ◦C").
            if degreeLike.contains(content), let tail, tail.isNumber || tail == "-" || tail == "−" {
                return Rendered(text: "°", glue: false, isNoteEvidence: false)
            }
            if let symbol = raisedSymbols[content] {
                return Rendered(text: symbol, glue: true, isNoteEvidence: false)
            }
            if isNoteLink || isCitation(content, tail: tail, prevWord: prevWord) {
                let body = citationForm(content)
                return Rendered(text: markString + body + markString, glue: true,
                                isNoteEvidence: isNoteLink || tail == nil, glueNext: tail == nil)
            }
            if let s = mapped(content, superscripts) { return Rendered(text: s, glue: true, isNoteEvidence: false) }
            // No Unicode form (e.g. e^iπ): caret notation keeps it readable.
            if let tail, tail.isLetter || tail.isNumber || tail == ")" {
                return Rendered(text: "^" + content, glue: true, isNoteEvidence: false)
            }
            return Rendered(text: content, glue: false, isNoteEvidence: false)
        }
    }

    /// Footnote/citation-shaped superscript, judged by what it sits on.
    static func isCitation(_ content: String, tail: Character?, prevWord: Substring) -> Bool {
        guard content.unicodeScalars.allSatisfy({ citationChars.contains($0) }) else { return false }
        let hasDigit = content.contains { $0.isASCII && $0.isNumber }
        let letters = content.filter { $0.isLetter }
        let hasSymbol = content.contains { noteSymbols.contains($0) }
        // Charges and signed exponents: Ca²⁺, 10⁻⁶.
        if let first = content.first, "-−‐".contains(first) { return false }
        if let last = content.last, "-−‐+".contains(last) { return false }

        guard let tail else {
            // Start of a line: a footnote label ("¹ See …").
            return hasDigit || hasSymbol || letters.count == 1
        }
        if tail.isNumber {
            // 10⁶, 2⁵ are exponents; "in 2019⁴", "COVID-19³" are citations.
            if hasSymbol && !hasDigit && letters.isEmpty { return true }
            guard hasDigit, letters.isEmpty else { return false }
            let number = prevWord.filter { $0.isNumber }
            if prevWord.hasSuffix("10") || number.count <= 2 { return false }
            return true
        }
        if !letters.isEmpty {
            // Affiliation letters: "Smith a", "Jones b,*" — single letters only,
            // after a real word (so xⁿ, eⁱ stay exponents).
            let parts = content.split(whereSeparator: { $0 == "," || $0 == ";" })
            guard parts.allSatisfy({ $0.count == 1 || $0.allSatisfy { $0.isNumber } }) else { return false }
            return trailingLetters(prevWord) >= 3 || !(tail.isLetter || tail.isNumber)
        }
        if hasDigit {
            // mc², m², cm³, x² are exponents: short letter runs.
            if tail.isLetter { return trailingLetters(prevWord) >= 3 }
            return true   // after punctuation/quotes/brackets: "memory.²", "again.”⁹"
        }
        return hasSymbol
    }

    // MARK: - Display (reader)

    /// The word as the reader shows it: marked citations removed (or just
    /// their invisible brackets removed, when showing them).
    static func displayed(_ word: String, showMarkers: Bool) -> String {
        guard word.contains(mark) else { return word }
        if showMarkers { return word.filter { $0 != mark } }
        var out = ""
        var inside = false
        for ch in word {
            if ch == mark { inside.toggle(); continue }
            if !inside { out.append(ch) }
        }
        return out
    }

    /// UTF-16 ranges a paragraph renderer should make invisible: the whole
    /// marked span when hiding, only the bracket characters when showing.
    static func hiddenRanges(in text: String, showMarkers: Bool) -> [NSRange] {
        guard text.contains(mark) else { return [] }
        let ns = text as NSString
        var ranges: [NSRange] = []
        var open: Int?
        var i = 0
        while i < ns.length {
            if ns.character(at: i) == 0x2063 {
                if showMarkers {
                    ranges.append(NSRange(location: i, length: 1))
                } else if let start = open {
                    ranges.append(NSRange(location: start, length: i - start + 1))
                    open = nil
                } else {
                    open = i
                }
            }
            i += 1
        }
        if let start = open, !showMarkers { ranges.append(NSRange(location: start, length: ns.length - start)) }
        return ranges
    }

    /// Super/subscript characters in a text (to tell whether a re-parse gained any).
    static func characterCount(in text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + (raisedScalars.contains($1) ? 1 : 0) }
    }

    private static let raisedScalars: CharacterSet = {
        var set = CharacterSet()
        for ch in superscripts.values { ch.unicodeScalars.forEach { set.insert($0) } }
        for ch in subscripts.values { ch.unicodeScalars.forEach { set.insert($0) } }
        for s in ["*", "†", "‡", ".", "·", "'"] { s.unicodeScalars.forEach { set.remove($0) } }
        "\u{2063}°".unicodeScalars.forEach { set.insert($0) }
        return set
    }()

    // MARK: - Document-level gate

    /// Keep markers only with evidence of notes; otherwise unwrap them into
    /// plain (always visible) superscripts. Never changes word counts.
    static func applyNoteGate(_ text: String, hasNoteEvidence: Bool) -> String {
        guard text.contains(mark) else { return text }
        if hasNoteEvidence || hasNotesSection(text) { return text }
        return text.replacingOccurrences(of: markString, with: "")
    }

    /// A References / Notes / Bibliography / … section: a paragraph that
    /// starts with the title, or (PDFs often run the heading into the list)
    /// a capitalized "References" in the second half followed by an entry.
    static func hasNotesSection(_ text: String) -> Bool {
        for para in text.components(separatedBy: "\n\n") {
            let trimmed = para.prefix(80).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
                .replacingOccurrences(of: "^(?:[0-9ivx]+\\.?\\s+)", with: "", options: .regularExpression)
            for title in notesTitles where lower.hasPrefix(title) {
                let rest = lower.dropFirst(title.count)
                guard let next = rest.first else { return true }
                // "References", "References:", "References 1. Walker…", "Notes [1] …"
                if next == ":" || next == "\n" { return true }
                if next == " ", let after = rest.dropFirst().first, after.isNumber || after == "[" { return true }
            }
        }
        let ns = text as NSString
        let half = NSRange(location: ns.length / 2, length: ns.length - ns.length / 2)
        return runInReferences.firstMatch(in: text, range: half) != nil
    }

    /// "… References Gustafsdottir SM, Ljosa V, …" / "… References 1. Bray …"
    private static let runInReferences = try! NSRegularExpression(
        pattern: "\\b(?:References|REFERENCES|Bibliography|BIBLIOGRAPHY|Works Cited|Literature Cited)\\s+(?:\\[?1[\\].]|\\p{Lu}[\\p{L}'\\-]+,?\\s+\\p{Lu}{1,3}[.,\\s])")

    // MARK: - Tables

    private static let notesTitles = [
        "references and notes", "references", "bibliography", "works cited", "literature cited",
        "endnotes", "footnotes", "notes", "citations", "sources"
    ]

    private static let ordinalSuffixes: Set<String> = ["st", "nd", "rd", "th", "e", "er", "re", "ème", "eme", "o", "a", "º", "ª"]
    private static let degreeLike: Set<String> = ["◦", "o", "°", "º", "∘"]
    private static let raisedSymbols: [String: String] = [
        "TM": "™", "™": "™", "SM": "℠", "℠": "℠", "®": "®", "R": "®", "©": "©"
    ]
    private static let noteSymbols: Set<Character> = ["*", "†", "‡", "§", "¶", "‖", "#"]
    private static let citationChars = CharacterSet(charactersIn: "0123456789,;–—-−‐*†‡§¶‖#abcdefghijklmnopqrstuvwxyz")

    private static func trailingLetters(_ word: Substring) -> Int {
        var n = 0
        for ch in word.reversed() {
            if ch.isLetter { n += 1 } else if n > 0 { break } else if ch.isPunctuation { continue } else { break }
        }
        return n
    }

    private static func citationForm(_ content: String) -> String {
        var out = ""
        for ch in content {
            switch ch {
            case "–", "—", "-", "−", "‐": out.append("⁻")
            case ";": out.append(",")
            default: out.append(superscripts[ch] ?? ch)
            }
        }
        return out
    }

    private static func mapped(_ content: String, _ table: [Character: Character]) -> String? {
        var out = ""
        for ch in content {
            guard let m = table[ch] else { return nil }
            out.append(m)
        }
        return out
    }

    private static let superscripts: [Character: Character] = {
        var t: [Character: Character] = [
            "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
            "+": "⁺", "-": "⁻", "−": "⁻", "–": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
            "a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "d": "ᵈ", "e": "ᵉ", "f": "ᶠ", "g": "ᵍ", "h": "ʰ", "i": "ⁱ",
            "j": "ʲ", "k": "ᵏ", "l": "ˡ", "m": "ᵐ", "n": "ⁿ", "o": "ᵒ", "p": "ᵖ", "r": "ʳ", "s": "ˢ",
            "t": "ᵗ", "u": "ᵘ", "v": "ᵛ", "w": "ʷ", "x": "ˣ", "y": "ʸ", "z": "ᶻ",
            "A": "ᴬ", "B": "ᴮ", "D": "ᴰ", "E": "ᴱ", "G": "ᴳ", "H": "ᴴ", "I": "ᴵ", "J": "ᴶ", "K": "ᴷ",
            "L": "ᴸ", "M": "ᴹ", "N": "ᴺ", "O": "ᴼ", "P": "ᴾ", "R": "ᴿ", "T": "ᵀ", "U": "ᵁ", "V": "ⱽ", "W": "ᵂ",
            ".": "·", "*": "*", "†": "†", "‡": "‡", "'": "′", "′": "′", "″": "″"
        ]
        for ch in "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁿⁱ" { t[ch] = ch }
        return t
    }()

    private static let subscripts: [Character: Character] = {
        var t: [Character: Character] = [
            "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
            "+": "₊", "-": "₋", "−": "₋", "–": "₋", "=": "₌", "(": "₍", ")": "₎",
            "a": "ₐ", "e": "ₑ", "o": "ₒ", "x": "ₓ", "h": "ₕ", "k": "ₖ", "l": "ₗ", "m": "ₘ", "n": "ₙ",
            "p": "ₚ", "s": "ₛ", "t": "ₜ", "i": "ᵢ", "j": "ⱼ", "r": "ᵣ", "u": "ᵤ", "v": "ᵥ", "ə": "ₔ"
        ]
        for ch in "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎" { t[ch] = ch }
        return t
    }()
}
