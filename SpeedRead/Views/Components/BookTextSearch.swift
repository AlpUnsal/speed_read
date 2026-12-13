import Foundation

/// Whole-book search over the reader's word list.
///
/// Matching is by word start, ignoring case and accents: "tin" finds "Tin"
/// and "tiny" but not "writing"; "evremonde" finds "Evrémonde". Several
/// words match as a phrase across consecutive words ("golden thread").
/// Parts of joined words count as words too, so "miss" finds "and—Miss".
final class BookTextSearch {
    /// Normalised form of each word (folded, edge punctuation trimmed).
    private let keys: [String]
    /// Parts of words joined by dashes or slashes, by word index.
    private let joinedParts: [Int: [String]]

    init(words: [String]) {
        var keys: [String] = []
        keys.reserveCapacity(words.count)
        var parts: [Int: [String]] = [:]
        for (i, word) in words.enumerated() {
            let key = Self.normalize(word)
            keys.append(key)
            if key.unicodeScalars.contains(where: { Self.joiners.contains($0) }) {
                parts[i] = key.unicodeScalars
                    .split(whereSeparator: { Self.joiners.contains($0) })
                    .map { Self.trim(String(String.UnicodeScalarView($0))) }
                    .filter { !$0.isEmpty }
            }
        }
        self.keys = keys
        self.joinedParts = parts
    }

    var wordCount: Int { keys.count }

    /// The query split into normalised terms; empty when there is nothing to find.
    static func terms(for query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace)
            .map { normalize(String($0)) }
            .filter { !$0.isEmpty }
    }

    /// Word indices where `terms` match, in reading order. Checks
    /// `isCancelled` now and then so a stale search can stop early.
    func matches(for terms: [String], isCancelled: () -> Bool) -> [Int] {
        guard let first = terms.first else { return [] }
        var result: [Int] = []
        let n = terms.count
        var i = 0
        let end = keys.count - n
        while i <= end {
            if i & 0x3FFF == 0, isCancelled() { return [] }
            if n == 1 {
                if startsWith(i, first) { result.append(i) }
            } else if endsWithWord(i, first) {
                var ok = true
                var k = 1
                while k < n - 1 {
                    if keys[i + k] != terms[k] { ok = false; break }
                    k += 1
                }
                if ok, startsWith(i + n - 1, terms[n - 1], firstPartOnly: true) {
                    result.append(i)
                }
            }
            i += 1
        }
        return result
    }

    // MARK: - Matching

    /// The word, or one of its joined parts, starts with `term`.
    private func startsWith(_ i: Int, _ term: String, firstPartOnly: Bool = false) -> Bool {
        let key = keys[i]
        if key.hasPrefix(term) { return true }
        guard let parts = joinedParts[i] else { return false }
        if firstPartOnly { return parts.first?.hasPrefix(term) ?? false }
        return parts.contains { $0.hasPrefix(term) }
    }

    /// The word, or its last joined part, is exactly `term` (a phrase's
    /// first word may follow a dash: "and—golden thread").
    private func endsWithWord(_ i: Int, _ term: String) -> Bool {
        if keys[i] == term { return true }
        return joinedParts[i]?.last == term
    }

    // MARK: - Normalising

    private static let joiners: Set<Unicode.Scalar> = ["-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{2015}", "/"]

    static func normalize(_ word: String) -> String {
        let folded = word
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
        return trim(folded)
    }

    /// Drops leading and trailing characters that aren't letters or digits
    /// (quotes, commas, brackets, raised markers), keeping any dashes inside.
    private static func trim(_ s: String) -> String {
        let scalars = s.unicodeScalars
        guard let start = scalars.firstIndex(where: { CharacterSet.alphanumerics.contains($0) }),
              let last = scalars.lastIndex(where: { CharacterSet.alphanumerics.contains($0) }) else {
            return ""
        }
        return String(String.UnicodeScalarView(scalars[start...last]))
    }
}
