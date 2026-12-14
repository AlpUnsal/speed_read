import SwiftUI

extension View {
    /// Real Liquid Glass on iOS 26, a thin material on earlier systems.
    /// Use for floating chrome (buttons, HUDs, control bars) — not for
    /// content cards, which should stay opaque so text stays legible.
    /// `legacyMaterial: false` leaves pre-26 systems untouched (for chrome
    /// that was deliberately bare before glass existed).
    @ViewBuilder
    func glassBackground<S: Shape>(in shape: S, interactive: Bool = false, legacyMaterial: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else if legacyMaterial {
            self.background(.ultraThinMaterial, in: shape)
        } else {
            self
        }
    }
}

/// Dismiss button for sheet toolbars. iOS 26 gets the system close button
/// (a glass ✕); earlier systems keep a themed text button.
struct SheetCloseButton: View {
    var title: String = "Done"
    let action: () -> Void
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        if #available(iOS 26.0, *) {
            Button(role: .close, action: action)
        } else {
            Button(action: action) {
                Text(title)
                    .font(.custom("EBGaramond-Regular", size: 16))
                    .foregroundColor(settings.accentColor)
            }
        }
    }
}

/// Every sheet looks and dismisses the same way: a grab bar to swipe it
/// down, the theme's background, and the close button top right.
private struct AppSheetStyle: ViewModifier {
    @ObservedObject private var settings = SettingsManager.shared

    func body(content: Content) -> some View {
        content
            .presentationDragIndicator(.visible)
            .presentationBackground(settings.backgroundColor)
    }
}

extension View {
    func appSheetStyle() -> some View {
        modifier(AppSheetStyle())
    }

    /// Forces a themed nav bar background on pre-26 systems only. On iOS 26
    /// the bar must stay clear so the scroll-edge glass effect works.
    @ViewBuilder
    func legacyNavigationBarBackground(_ color: Color) -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            self.toolbarBackground(color, for: .navigationBar)
        }
    }
}
