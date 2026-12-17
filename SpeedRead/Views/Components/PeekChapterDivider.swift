import SwiftUI

/// Where a chapter ends in the context-peek word wheel: a short hairline on
/// each side of the next chapter's label, sitting in the space between the
/// last word of one chapter and the first word of the next. Never shares a
/// row with a word.
struct PeekChapterDivider: View {
    /// "Chapter II", or the chapter's name when it has no label.
    let title: String
    /// Labels are set in small tracked capitals, names in italic.
    let isLabel: Bool
    let fontName: String
    let color: Color
    /// 1 beside the centre word, fading toward the ends like the words do.
    var strength: Double = 1

    var body: some View {
        HStack(spacing: 12) {
            rule
            Group {
                if isLabel {
                    Text(title.uppercased())
                        .font(ReaderFonts.font(name: fontName, size: 11))
                        .tracking(2)
                } else {
                    Text(title)
                        .font(ReaderFonts.font(name: fontName, size: 13))
                        .italic()
                }
            }
            .foregroundColor(color)
            .lineLimit(1)
            .truncationMode(.tail)
            rule
        }
        .frame(maxWidth: 280)
        .opacity(strength)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chapter break, \(title)")
    }

    private var rule: some View {
        Rectangle()
            .fill(color.opacity(0.5))
            .frame(width: 28, height: 0.5)
    }
}

/// Vertical positions for the peek wheel, measured from the centre word so
/// the word under the centre line is always the peek index. A chapter
/// boundary opens a little extra space for its divider; words pushed past
/// the wheel's usual reach are left out rather than crowding the edges.
struct PeekWheelLayout {
    struct Row: Identifiable {
        /// Offset from the centre word, in words.
        let offset: Int
        let y: CGFloat
        var id: Int { offset }
    }
    struct Divider: Identifiable {
        /// Word index of the chapter's first word (the one below the divider).
        let start: Int
        let y: CGFloat
        var id: Int { start }
    }

    let rows: [Row]
    let dividers: [Divider]

    init(center: Int, total: Int, halfCount: Int,
         pitch: CGFloat, dividerSpace: CGFloat, chapterStarts: [Int]) {
        var rows = [Row(offset: 0, y: 0)]
        var dividers: [Divider] = []
        let reach = CGFloat(halfCount) * pitch + 0.5
        guard center >= 0, center < total else {
            self.rows = []; self.dividers = []; return
        }
        for dir in [1, -1] {
            var y: CGFloat = 0
            var k = 0
            while true {
                k += 1
                let index = center + dir * k
                guard index >= 0, index < total else { break }
                // Between `index` and its neighbour toward the centre: the
                // later of the two words is the one that may start a chapter.
                let later = dir > 0 ? index : index + 1
                var step = pitch
                if Self.hasStart(in: chapterStarts, after: later - 1, through: later) {
                    step += dividerSpace
                    let mid = y + CGFloat(dir) * step / 2
                    if abs(mid) <= reach { dividers.append(Divider(start: later, y: mid)) }
                }
                y += CGFloat(dir) * step
                guard abs(y) <= reach else { break }
                rows.append(Row(offset: dir * k, y: y))
            }
        }
        self.rows = rows
        self.dividers = dividers
    }

    /// Whether a chapter starts at any word in `lo+1 ... hi`. `starts` is
    /// sorted; a binary search keeps this cheap on every drag event, even
    /// in books with hundreds of chapters.
    static func hasStart(in starts: [Int], after lo: Int, through hi: Int) -> Bool {
        guard hi > lo else { return false }
        var low = 0, high = starts.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] <= lo { low = mid + 1 } else { high = mid }
        }
        return low < starts.count && starts[low] <= hi
    }
}
