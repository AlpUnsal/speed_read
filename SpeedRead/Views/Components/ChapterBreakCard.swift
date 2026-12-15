import SwiftUI

/// The title card between two chapters in speed reading. Sits where the word
/// normally is and always fits the space it's given: the name wraps onto as
/// many lines as it needs, steps down in size if that's still too tall, and
/// as a last resort scales down rather than ever being cut off.
struct ChapterBreakCard: View {
    let chapterBreak: ChapterBreak
    /// Largest size for the chapter name; smaller steps are tried after it.
    var nameSize: CGFloat = 34

    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        ViewThatFits(in: .vertical) {
            ForEach(sizeSteps, id: \.self) { size in
                content(nameSize: size)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Nothing fit (a paragraph-long title in landscape): shrink it.
            content(nameSize: sizeSteps.last ?? 18)
                .minimumScaleFactor(0.3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var sizeSteps: [CGFloat] {
        [1.0, 0.85, 0.72, 0.6, 0.5].map { (nameSize * $0).rounded() }
    }

    private func content(nameSize: CGFloat) -> some View {
        let small = max(13, nameSize * 0.46)
        return VStack(spacing: nameSize * 0.32) {
            if let context = chapterBreak.context {
                Text(context)
                    .font(ReaderFonts.font(name: settings.fontName, size: small + 1))
                    .italic()
                    .foregroundColor(settings.secondaryTextColor)
                    .padding(.bottom, nameSize * 0.2)
            }
            if let label = chapterBreak.label {
                Text(label.uppercased())
                    .font(ReaderFonts.font(name: settings.fontName, size: small))
                    .tracking(small * 0.18)
                    .foregroundColor(settings.secondaryTextColor)
            }
            Text(chapterBreak.name)
                .font(ReaderFonts.font(name: settings.fontName, size: nameSize))
                .foregroundColor(settings.textColor)
                .lineSpacing(nameSize * 0.08)
        }
        .multilineTextAlignment(.center)
    }
}
