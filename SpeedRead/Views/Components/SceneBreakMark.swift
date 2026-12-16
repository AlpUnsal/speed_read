import SwiftUI

/// A scene break in speed reading ("* * *", ". . ." between paragraphs): a
/// moment where time passes in the story. A dot in the focus-letter color
/// appears exactly where the focus letter always is, two quieter dots open
/// out from it to either side, they rest for a beat, then all three fade.
/// The mark and the words never share the screen: the first dot comes in
/// `gap` after the last word left, and the dots are fully gone `gap` before
/// the next word arrives.
struct SceneBreakMark: View {
    /// The reader's current word size, so the mark scales with it.
    let fontSize: CGFloat
    /// The focus letter's color, for the middle dot.
    let highlight: Color
    /// The word color, for the two outer dots.
    let text: Color
    /// How long the reader holds on the break, start to next word.
    let duration: Double
    /// While paused the mark stays up; it only leaves on its way to a word.
    let isPlaying: Bool

    /// Breathing room between the last word leaving and the first dot, and
    /// between the last dot leaving and the next word.
    static let gap: Double = 0.07
    private static let centerIn: Double = 0.18
    private static let outerDelay: Double = 0.08
    private static let outerIn: Double = 0.24
    private static let fadeOut: Double = 0.16

    @State private var centerShown = false
    @State private var outerShown = false
    @State private var leaving = false
    @State private var exit: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            // Same anchor as WordDisplayView: the focus letter's center.
            let anchorX = geo.size.width * 0.325
            let y = geo.size.height / 2
            let dot = max(4, fontSize * 0.1)
            let spacing = fontSize * 0.55

            ZStack {
                ForEach([-1, 1], id: \.self) { side in
                    Circle()
                        .fill(text.opacity(0.55))
                        .frame(width: dot, height: dot)
                        .position(x: anchorX + CGFloat(side) * spacing * (outerShown ? 1 : 0.35),
                                  y: y)
                        .opacity(outerShown ? 1 : 0)
                }
                Circle()
                    .fill(highlight)
                    .frame(width: dot, height: dot)
                    .scaleEffect(centerShown ? 1 : 0.4)
                    .position(x: anchorX, y: y)
                    .opacity(centerShown ? 1 : 0)
            }
            .opacity(leaving ? 0 : 1)
        }
        .allowsHitTesting(false)
        .accessibilityLabel("Scene break")
        .onAppear {
            withAnimation(.easeOut(duration: Self.centerIn).delay(Self.gap)) {
                centerShown = true
            }
            withAnimation(.timingCurve(0.2, 0.8, 0.3, 1, duration: Self.outerIn)
                .delay(Self.gap + Self.outerDelay)) {
                outerShown = true
            }
            scheduleExit(playing: isPlaying)
        }
        // Use the new value: the view's own copy can still be the old one here.
        .onChange(of: isPlaying) { _, playing in scheduleExit(playing: playing) }
        .onDisappear { exit?.cancel() }
    }

    /// Fades the dots out so they're fully gone `gap` before the next word.
    private func scheduleExit(playing: Bool) {
        exit?.cancel()
        guard playing else {
            withAnimation(.easeOut(duration: 0.15)) { leaving = false }
            return
        }
        let wait = max(0, duration - Self.fadeOut - Self.gap)
        exit = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: Self.fadeOut)) { leaving = true }
        }
    }
}

#Preview {
    ZStack {
        Color(hex: "1A1A1A")
        SceneBreakMark(fontSize: 48, highlight: Color(hex: "E63946"),
                       text: Color(hex: "E5E5E5"), duration: 0.8, isPlaying: false)
    }
}
