import SwiftUI

/// What the reader just skipped, and where they tapped to do it.
struct SkipFlash: Equatable {
    enum Direction { case backward, forward }
    let direction: Direction
    var seconds: Int
    /// Changes on every skip, so a repeat can bloom again.
    var tick: Int
    /// Where the skip came from, in global coordinates; nil for the skip
    /// buttons, which glow from a fixed spot on their side instead.
    var origin: CGPoint?
    /// Changes only when a new run of skips starts.
    let id: UUID
    /// Set when the run is over: the glow dissolves, and another skip the
    /// same way before it's gone brings it straight back.
    var leaving = false
}

/// The skip mark: a soft glow that blooms out from where the reader tapped,
/// a faint pool of the theme's text color with no edge anywhere, with the
/// seconds set quietly at its heart. Each further skip the same way blooms
/// again from the newest tap, a shade darker, while the number rolls on
/// (10, 20, 30). When the run ends it dissolves where it is.
struct SkipIndicator: View {
    let flash: SkipFlash
    /// The theme's word color; the glow is a whisper of it.
    let shade: Color
    /// The theme's quiet text color, for the number.
    let ink: Color
    let isDark: Bool
    let fontName: String
    /// The reading line's center, in the reader's (safe-area) coordinates.
    let lineY: CGFloat
    /// The reader's largest word size (48 × size setting × landscape scale):
    /// the number is sized and kept off the word from it.
    let lineFontSize: CGFloat
    /// The reader's safe area; this view itself spans the whole screen.
    let safeArea: EdgeInsets

    /// How long the glow takes to dissolve.
    static let exitDuration: Double = 0.45
    /// Darkening steps for repeated skips.
    static let maxLevel = 3

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// One per skip in the run; the newest is the glow, older ones are
    /// fading out beneath it.
    @State private var pulses: [Pulse] = []
    @State private var numberShown = false
    /// The number as drawn: follows `flash.seconds` a moment later, so it
    /// rolls just after the glow starts to bloom.
    @State private var shownSeconds = 10
    @State private var numberCenter: CGPoint?

    private struct Pulse: Identifiable, Equatable {
        let id = UUID()
        let center: CGPoint
        let level: Int
    }

    var body: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .global)
            let size = geo.size
            let radius = min(size.width, size.height) * 0.46
            let numberSize = min(max(lineFontSize * 0.4, 18), 26)
            ZStack(alignment: .topLeading) {
                ForEach(pulses) { pulse in
                    GlowPulse(center: pulse.center, radius: radius * (1 + 0.06 * CGFloat(pulse.level)),
                              color: shade, alpha: alpha(level: pulse.level),
                              isNewest: pulse.id == pulses.last?.id,
                              leaving: flash.leaving, reduceMotion: reduceMotion)
                }

                // The seconds, with a small arrow just above them pointing
                // the way the skip went, as wide as the digits.
                let mark = Self.mark(numberSize: numberSize)
                VStack(spacing: mark.gap) {
                    SkipArrow(pointsLeft: flash.direction == .backward)
                        .fill(ink.opacity(0.85))
                        .frame(width: digitsWidth(numberSize: numberSize), height: mark.arrow)
                    Text("\(shownSeconds)")
                        .font(ReaderFonts.font(name: fontName, size: numberSize))
                        .monospacedDigit()
                        .foregroundColor(ink.opacity(0.85))
                        .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(shownSeconds)))
                        .fixedSize()
                }
                .opacity(numberShown ? 1 : 0)
                .scaleEffect(reduceMotion || numberShown ? 1 : 0.85)
                // Keeps the digits themselves on the point, the arrow above.
                .offset(y: -(mark.arrow + mark.gap) / 2)
                .position(numberCenter ?? .zero)
            }
            .frame(width: size.width, height: size.height)
            .onAppear {
                let tap = glowCenter(in: size, origin: frame.origin)
                let point = numberPoint(for: tap, in: size, numberSize: numberSize)
                let center = leaning(tap, toward: point)
                shownSeconds = flash.seconds
                numberCenter = point
                // Start on the next turn of the run loop, once the jump to the
                // new word has rendered, so the bloom's first frames aren't lost.
                DispatchQueue.main.async {
                    pulses = [Pulse(center: center, level: 0)]
                    withAnimation(.easeOut(duration: reduceMotion ? 0.2 : 0.3).delay(reduceMotion ? 0 : 0.06)) {
                        numberShown = true
                    }
                }
            }
            .onChange(of: flash.tick) { _, tick in
                let tap = glowCenter(in: size, origin: frame.origin)
                let seconds = flash.seconds
                let point = numberPoint(for: tap, in: size, numberSize: numberSize)
                let center = leaning(tap, toward: point)
                DispatchQueue.main.async { bloomAgain(at: center, level: min(tick, Self.maxLevel),
                                                      seconds: seconds, numberAt: point) }
            }
            .onChange(of: flash.leaving) { _, leaving in
                withAnimation(leaving ? .easeIn(duration: 0.22) : .easeOut(duration: 0.2)) {
                    numberShown = !leaving
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The arrow's height and its gap to the digits (the gap is negative:
    /// the text's line box has room above the figures already).
    private static func mark(numberSize: CGFloat) -> (arrow: CGFloat, gap: CGFloat) {
        (arrow: max(6, numberSize * 0.34), gap: -numberSize * 0.06)
    }

    /// The digits' width as drawn (tabular figures, all one width), so the
    /// arrow spans exactly two of them, or three from 100.
    private func digitsWidth(numberSize: CGFloat) -> CGFloat {
        let font = ReaderFonts.uiFont(name: fontName, size: numberSize)
        let figure = ("0" as NSString).size(withAttributes: [.font: font]).width
        return figure * CGFloat(String(shownSeconds).count)
    }

    /// Light enough to read through, a touch stronger on dark themes where
    /// a pale glow on black reads fainter; each repeat a step darker.
    private func alpha(level: Int) -> Double {
        (isDark ? 0.075 : 0.055) * (1 + 0.32 * Double(min(level, Self.maxLevel)))
    }

    /// The tap point in this view's space; for the buttons, a spot on that
    /// side just below the reading line, mirrored left and right, where the
    /// number sits at its heart.
    private func glowCenter(in size: CGSize, origin: CGPoint) -> CGPoint {
        if let tap = flash.origin {
            return CGPoint(x: tap.x - origin.x, y: tap.y - origin.y)
        }
        let content = size.width - safeArea.leading - safeArea.trailing
        let x = flash.direction == .backward
            ? safeArea.leading + content * 0.16
            : size.width - safeArea.trailing - content * 0.16
        return CGPoint(x: x, y: safeArea.top + lineY + lineFontSize * 1.3)
    }

    /// When the number has had to step off the word, the glow leans part of
    /// the way after it, so the number still sits in it rather than at its
    /// rim, while the glow stays mostly where the finger was.
    private func leaning(_ tap: CGPoint, toward number: CGPoint) -> CGPoint {
        CGPoint(x: tap.x, y: tap.y + (number.y - tap.y) * 0.45)
    }

    /// The number sits at the glow's heart, but never on the word: near the
    /// reading line it steps off the word's band, to whichever side the tap
    /// was on; and it stays clear of the top and bottom bars.
    /// The arrow above the digits counts as part of the number's block.
    private func numberPoint(for center: CGPoint, in size: CGSize, numberSize: CGFloat) -> CGPoint {
        let line = safeArea.top + lineY
        let mark = Self.mark(numberSize: numberSize)
        let below = numberSize * 0.6
        let above = below + mark.arrow + mark.gap
        let word = lineFontSize * 0.7 + 6
        var y = center.y
        let dy = y - line
        if dy < 0, -dy < word + below { y = line - word - below }
        if dy >= 0, dy < word + above { y = line + word + above }
        let top = safeArea.top + 90 + mark.arrow + mark.gap
        let bottom = size.height - safeArea.bottom - 110
        y = min(max(y, top), bottom)
        let inset = numberSize * 1.2
        let x = min(max(center.x, safeArea.leading + inset), size.width - safeArea.trailing - inset)
        return CGPoint(x: x, y: y)
    }

    private func bloomAgain(at center: CGPoint, level: Int, seconds: Int, numberAt point: CGPoint) {
        pulses.append(Pulse(center: center, level: level))
        withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.86)) {
            numberCenter = point
        }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.9).delay(reduceMotion ? 0 : 0.06)) {
            shownSeconds = seconds
        }
        // Older pulses have faded by now; drop them.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard let newest = pulses.last?.id else { return }
            pulses.removeAll { $0.id != newest }
        }
    }
}

/// A small caption arrow: a thin shaft and a filled head, pointing left or
/// right across its whole frame.
private struct SkipArrow: Shape {
    let pointsLeft: Bool

    func path(in rect: CGRect) -> Path {
        let h = rect.height
        let head = min(h * 0.95, rect.width * 0.45)
        let shaft = max(1, h * 0.17)
        var p = Path()
        // Drawn pointing right, then mirrored for back.
        p.addRect(CGRect(x: rect.minX, y: rect.midY - shaft / 2,
                         width: rect.width - head * 0.6, height: shaft))
        p.move(to: CGPoint(x: rect.maxX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX - head, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - head, y: rect.maxY))
        p.closeSubpath()
        guard pointsLeft else { return p }
        return p.applying(CGAffineTransform(translationX: rect.midX, y: 0)
            .scaledBy(x: -1, y: 1).translatedBy(x: -rect.midX, y: 0))
    }
}

/// One bloom of the glow: a gaussian falloff around `center` that grows out
/// from the tap and settles, fades when a newer bloom takes over, and
/// dissolves (spreading a little) when the run ends.
private struct GlowPulse: View {
    let center: CGPoint
    let radius: CGFloat
    let color: Color
    let alpha: Double
    let isNewest: Bool
    let leaving: Bool
    let reduceMotion: Bool

    @State private var grown = false

    private static let samples = 14

    var body: some View {
        let visible = grown && isNewest && !leaving
        let scale: CGFloat = reduceMotion ? 1 : (leaving && grown ? 1.1 : (grown ? 1 : 0.32))
        RadialGradient(gradient: Gradient(stops: stops), center: .center,
                       startRadius: 0, endRadius: radius)
            .frame(width: radius * 2, height: radius * 2)
            .scaleEffect(scale)
            .opacity(visible ? 1 : 0)
            .position(center)
            .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.6, dampingFraction: 0.88),
                       value: grown)
            .animation(.easeOut(duration: reduceMotion ? 0.2 : 0.4), value: isNewest)
            .animation(reduceMotion ? .easeIn(duration: 0.25)
                                    : .timingCurve(0.4, 0, 0.7, 1, duration: SkipIndicator.exitDuration),
                       value: leaving)
            .onAppear { grown = true }
    }

    /// A wide gaussian, exp(−2.4 t²), eased to exactly zero at the rim so
    /// there's no edge.
    private var stops: [Gradient.Stop] {
        (0...Self.samples).map { i in
            let t = Double(i) / Double(Self.samples)
            let g = exp(-2.4 * t * t) - exp(-2.4) * t * t
            return .init(color: color.opacity(alpha * max(0, g)), location: t)
        }
    }
}

#Preview {
    ZStack {
        Color(hex: "FDFBD4")
        SkipIndicator(flash: SkipFlash(direction: .forward, seconds: 20, tick: 1,
                                       origin: CGPoint(x: 300, y: 520), id: UUID()),
                      shade: Color(hex: "1A1A1A"), ink: Color(hex: "666666"), isDark: false,
                      fontName: "EBGaramond-Regular", lineY: 400, lineFontSize: 48,
                      safeArea: EdgeInsets())
    }
    .ignoresSafeArea()
}
