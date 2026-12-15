import SwiftUI
import UIKit

/// The one place a font setting becomes a real font. Every reader font must
/// resolve here: some of them (New York) only exist as a system design and
/// can't be looked up by name — `UIFont(name:)` silently returns nil and the
/// text falls back to San Francisco.
enum ReaderFonts {
    /// Settings names for fonts iOS only offers as a system design.
    private static let systemDesigns: [String: UIFontDescriptor.SystemDesign] = [
        "NewYork-Regular": .serif,
        "NewYork-Medium": .serif,
        "NewYork-Semibold": .serif,
    ]

    /// With the iPhone's Bold Text setting on (Accessibility → Display &
    /// Text Size), iOS thickens its own fonts but can't touch ours, so each
    /// reader font steps up one weight here, as the system fonts do.
    private static let boldTextVariants: [String: String] = [
        "EBGaramond-Regular": "EBGaramond-Medium",
        "NewYork-Regular": "NewYork-Semibold",
        "TimesNewRomanPSMT": "TimesNewRomanPS-BoldMT",
        "Georgia": "Georgia-Bold",
        "AvenirNext-Regular": "AvenirNext-DemiBold",
        "HelveticaNeue-Light": "HelveticaNeue",
    ]

    /// The font actually drawn for a setting: its Bold Text step when that
    /// accessibility setting is on.
    static func effectiveName(_ name: String) -> String {
        guard UIAccessibility.isBoldTextEnabled, let bolder = boldTextVariants[name] else { return name }
        return bolder
    }

    static func uiFont(name: String, size: CGFloat) -> UIFont {
        let name = effectiveName(name)
        if let design = systemDesigns[name] {
            let weight: UIFont.Weight = name.hasSuffix("-Semibold") ? .semibold
                : name.hasSuffix("-Medium") ? .medium : .regular
            let system = UIFont.systemFont(ofSize: size, weight: weight)
            guard let descriptor = system.fontDescriptor.withDesign(design) else { return system }
            return UIFont(descriptor: descriptor, size: size)
        }
        return UIFont(name: name, size: size) ?? .systemFont(ofSize: size)
    }

    static func font(name: String, size: CGFloat) -> Font {
        Font(uiFont(name: name, size: size) as CTFont)
    }

    /// True when `name` resolves to a real font (not the system fallback).
    static func exists(_ name: String) -> Bool {
        systemDesigns[name] != nil || UIFont(name: name, size: 12) != nil
    }

    // MARK: - Measure

    private static var averageWidthCache: [String: CGFloat] = [:]

    /// Average width of a character of running text, as a fraction of the
    /// point size — for estimating how many characters fit on a line.
    /// Main thread only.
    static func averageCharWidth(name: String) -> CGFloat {
        let name = effectiveName(name)
        if let cached = averageWidthCache[name] { return cached }
        let sample = "the quick brown fox jumps over a lazy dog, and then some more words. " as NSString
        let width = sample.size(withAttributes: [.font: uiFont(name: name, size: 100)]).width
        let ratio = width / CGFloat(sample.length) / 100
        averageWidthCache[name] = ratio
        return ratio
    }

    // MARK: - Optical Size

    /// x-height of a typical book serif (Georgia ≈ 0.48, New York ≈ 0.45),
    /// as a fraction of the point size.
    private static let referenceXHeight: CGFloat = 0.46
    private static var xHeightCache: [String: CGFloat] = [:]

    /// The point size at which `name` looks as big as a typical book serif
    /// at `size`. Fonts differ a lot at the same point size — EB Garamond's
    /// small x-height makes it read a size or two smaller than Georgia.
    /// Main thread only.
    static func opticalSize(name: String, size: CGFloat) -> CGFloat {
        let name = effectiveName(name)
        let ratio: CGFloat
        if let cached = xHeightCache[name] {
            ratio = cached
        } else {
            let probe = uiFont(name: name, size: 100)
            ratio = probe.xHeight / 100
            xHeightCache[name] = ratio
        }
        guard ratio > 0.2 else { return size }
        return size * min(1.2, max(0.9, referenceXHeight / ratio))
    }
}
