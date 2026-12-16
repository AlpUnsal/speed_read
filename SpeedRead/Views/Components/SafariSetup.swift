import SwiftUI

/// What the app knows about the Safari extension. iOS can't tell an app
/// whether its Safari extension is turned on, so the extension reports in
/// itself: every time it opens, its native handler stamps the shared App
/// Group defaults. The share extension stamps them too when someone shares
/// a web article, which is the moment the app offers the Safari setup once.
enum SafariExtensionStatus {
    private static let defaults = UserDefaults(suiteName: "group.com.alpunsal.axilo")
    private static let lastUsedKey = "safariExtensionLastUsed"
    private static let webShareKey = "lastWebArticleShare"
    private static let nudgeShownKey = "safariSetupNudgeShown"

    /// The extension has opened Axilo in Safari at least once.
    static var hasBeenUsed: Bool {
        defaults?.object(forKey: lastUsedKey) != nil
    }

    /// Called by the Safari extension's native handler.
    static func noteUsed() {
        defaults?.set(Date(), forKey: lastUsedKey)
    }

    /// Called by the share extension when a web article comes in.
    static func noteWebShare() {
        defaults?.set(Date(), forKey: webShareKey)
    }

    /// Someone has shared a web article but never used the extension, and
    /// hasn't been shown the setup yet. Asking marks it shown, so it's once.
    static func takeNudge() -> Bool {
        guard let defaults,
              defaults.object(forKey: webShareKey) != nil,
              !hasBeenUsed,
              !defaults.bool(forKey: nudgeShownKey) else { return false }
        defaults.set(true, forKey: nudgeShownKey)
        return true
    }
}

/// The Safari steps: a line of intro, then the step-by-step image.
/// Used by Settings, the Inbox and the one-time nudge.
struct SafariSetupGuide: View {
    @ObservedObject private var settings = SettingsManager.shared
    var intro: String = "Open any article in Axilo without leaving Safari. It takes a minute to set up, once."

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if SafariExtensionStatus.hasBeenUsed {
                Label("You're set up. Tap the page icon, then Axilo, on any article.",
                      systemImage: "checkmark.circle")
                    .font(.custom("EBGaramond-Regular", size: 17))
                    .foregroundStyle(settings.secondaryTextColor)
            } else {
                Text(intro)
                    .font(.custom("EBGaramond-Regular", size: 17))
                    .foregroundStyle(settings.secondaryTextColor)
                    .lineSpacing(2)
            }

            // The image keeps a blank band on top for the full-screen
            // viewer's close button; trimmed here, where nothing covers it.
            Color.clear
                .aspectRatio(1424.0 / 2560.0, contentMode: .fit)
                .overlay(alignment: .bottom) {
                    // Fills the width; the extra height spills off the top.
                    Image("tutorial_extension_screen")
                        .resizable()
                        .scaledToFill()
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(settings.textColor.opacity(0.08), lineWidth: 0.5)
                )
                .accessibilityLabel("In Safari: tap the page icon, tap Manage Extensions, turn on Axilo, tap Axilo, tap Always Allow, then choose Every Website.")
        }
        .padding(.horizontal, 4)
    }
}

/// The Safari steps as their own sheet (Inbox button and one-time nudge).
struct SafariSetupSheet: View {
    @ObservedObject private var settings = SettingsManager.shared
    @Environment(\.dismiss) private var dismiss
    var intro: String? = nil

    var body: some View {
        NavigationStack {
            ZStack {
                settings.backgroundColor.ignoresSafeArea()
                ScrollView {
                    if let intro {
                        SafariSetupGuide(intro: intro)
                            .padding(16)
                    } else {
                        SafariSetupGuide()
                            .padding(16)
                    }
                }
            }
            .navigationTitle("Read in Safari")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SheetCloseButton { dismiss() }
                }
            }
            .legacyNavigationBarBackground(settings.backgroundColor)
        }
    }
}
