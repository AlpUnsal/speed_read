import SwiftUI

/// Pages pushed from the main Settings sheet.
private enum SettingsPage: Hashable {
    case speedReading
    case font
    case deviceBooks
    case safari
}

/// Settings sheet. The main page holds what people change most (look and
/// default mode); speed-reading options and Device Books sit one tap away.
struct SettingsView: View {
    @ObservedObject var settings = SettingsManager.shared
    @ObservedObject var deviceScanner = DeviceBookScanner.shared
    @Environment(\.dismiss) private var dismiss

    /// The reader session's active mode, when opened from inside the reader.
    /// Reader mode is per-document; nil (opened from Home) falls back to the default.
    var sessionMode: ReaderMode? = nil
    /// The word the reader is on, shown in the live preview. Nil uses a sample word.
    var previewWord: String? = nil

    private var effectiveMode: ReaderMode { sessionMode ?? settings.readerMode }

    private var resolvedPreviewWord: String {
        let trimmed = previewWord?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Reading" : trimmed
    }

    var body: some View {
        let close = dismiss
        NavigationStack {
            SettingsPageScaffold(title: "Settings", onClose: { close() }) {
                SettingsWordPreview(word: resolvedPreviewWord,
                                    highlightsAnchor: effectiveMode == .rsvp,
                                    showsReadingAids: false)
                appearanceSection
                readingSection
                librarySection

                Text("Axilo v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                    .font(.custom("EBGaramond-Regular", size: 14))
                    .foregroundColor(settings.mutedTextColor)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
            .navigationDestination(for: SettingsPage.self) { page in
                switch page {
                case .speedReading:
                    SpeedReadingSettingsPage(previewWord: resolvedPreviewWord, onClose: { close() })
                case .font:
                    FontSettingsPage(previewWord: resolvedPreviewWord,
                                     highlightsAnchor: effectiveMode == .rsvp,
                                     onClose: { close() })
                case .deviceBooks:
                    DeviceBooksSettingsPage(onClose: { close() })
                case .safari:
                    SettingsPageScaffold(title: "Safari Extension", onClose: { close() }) {
                        SafariSetupGuide()
                    }
                }
            }
        }
        .preferredColorScheme(settings.theme.colorScheme)
        .accentColor(settings.accentColor)
        .presentationBackground(settings.backgroundColor)
        .presentationDragIndicator(.visible)
    }

    // MARK: - Sections

    private var appearanceSection: some View {
        SettingsSection("Appearance") {
            SettingsCard {
                themeSwatches
                SettingsDivider()
                textSizeRow
                SettingsDivider()
                NavigationLink(value: SettingsPage.font) {
                    SettingsNavigationRow(title: "Font",
                                          value: SettingsManager.displayName(forFont: settings.fontName),
                                          valueFont: settings.fontName)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var readingSection: some View {
        SettingsSection("Reading") {
            SettingsCard {
                SettingsPickerRow(title: "New Books Open In", maxWidth: 160) {
                    Picker("New Books Open In", selection: $settings.readerMode) {
                        ForEach(ReaderMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                }
                SettingsDivider()
                SettingsToggleRow(title: "Show Citation Numbers", isOn: $settings.showCitationMarkers)
                SettingsDivider()
                NavigationLink(value: SettingsPage.speedReading) {
                    SettingsNavigationRow(title: "Speed Reading",
                                          value: settings.smartPacing
                                            ? "Pacing \(settings.smartPacingIntensity.label)"
                                            : "Pacing off")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var librarySection: some View {
        SettingsSection("Library") {
            SettingsCard {
                NavigationLink(value: SettingsPage.deviceBooks) {
                    SettingsNavigationRow(title: "Device Books",
                                          value: deviceScanner.folderName ?? "Not set up")
                }
                .buttonStyle(.plain)
                SettingsDivider()
                NavigationLink(value: SettingsPage.safari) {
                    // iOS can't tell us whether the extension is on; we only
                    // know once it has opened Axilo. Until then, claim nothing
                    // (people set up before this version would read "Not set up").
                    SettingsNavigationRow(title: "Safari Extension",
                                          value: SafariExtensionStatus.hasBeenUsed ? "On" : nil)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Rows

    private var themeSwatches: some View {
        HStack(spacing: 0) {
            ForEach(Array(AppTheme.allCases.enumerated()), id: \.element) { index, theme in
                if index > 0 { Spacer(minLength: 4) }
                let isSelected = settings.theme == theme
                Button {
                    settings.theme = theme
                } label: {
                    Circle()
                        .fill(settings.backgroundColor(for: theme))
                        .frame(width: 30, height: 30)
                        .overlay(Circle().stroke(Color.gray.opacity(0.4), lineWidth: 1))
                        .overlay(
                            Circle()
                                .stroke(settings.accentColor, lineWidth: 2)
                                .padding(-4)
                                .opacity(isSelected ? 1 : 0)
                        )
                        .contentShape(Circle().inset(by: -6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(theme.rawValue)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
    }

    private var textSizeRow: some View {
        HStack(spacing: 14) {
            Text("A")
                .font(.custom("EBGaramond-Regular", size: 14))
                .foregroundColor(settings.textColor)
                .accessibilityHidden(true)
            Slider(value: $settings.fontSizeMultiplier, in: 0.5...1.25, step: 0.05)
                .tint(settings.accentColor)
                .accessibilityLabel("Text Size")
            Text("A")
                .font(.custom("EBGaramond-Regular", size: 24))
                .foregroundColor(settings.textColor)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - Pushed pages

private struct SpeedReadingSettingsPage: View {
    @ObservedObject var settings = SettingsManager.shared
    let previewWord: String
    let onClose: () -> Void

    var body: some View {
        SettingsPageScaffold(title: "Speed Reading", onClose: onClose) {
            SettingsWordPreview(word: previewWord, highlightsAnchor: true, showsReadingAids: true)

            VStack(alignment: .leading, spacing: 10) {
                SettingsCard {
                    SettingsToggleRow(title: "Smart Pacing", isOn: $settings.smartPacing)
                    if settings.smartPacing {
                        SettingsDivider()
                        SettingsPickerRow(title: "Strength", maxWidth: 180) {
                            Picker("Strength", selection: $settings.smartPacingIntensity) {
                                ForEach(SmartPacingIntensity.allCases) { intensity in
                                    Text(intensity.label).tag(intensity)
                                }
                            }
                        }
                    }
                }
                SettingsCaption("Slows down on long or unfamiliar words.")
            }

            SettingsCard {
                SettingsToggleRow(title: "Focus Lines", isOn: $settings.showORPEmphasisLines)
                SettingsDivider()
                SettingsToggleRow(title: "Dialogue Indicator", isOn: $settings.showDialogueIndicator)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: settings.smartPacing)
    }
}

private struct FontSettingsPage: View {
    @ObservedObject var settings = SettingsManager.shared
    let previewWord: String
    let highlightsAnchor: Bool
    let onClose: () -> Void

    var body: some View {
        SettingsPageScaffold(title: "Font", onClose: onClose) {
            SettingsWordPreview(word: previewWord, highlightsAnchor: highlightsAnchor, showsReadingAids: false)

            SettingsCard {
                ForEach(Array(settings.availableFonts.enumerated()), id: \.element) { index, font in
                    if index > 0 { SettingsDivider() }
                    Button {
                        settings.fontName = font
                    } label: {
                        HStack {
                            Text(SettingsManager.displayName(forFont: font))
                                .font(ReaderFonts.font(name: font, size: 18))
                                .foregroundColor(settings.textColor)
                            Spacer()
                            if settings.fontName == font {
                                Image(systemName: "checkmark")
                                    .foregroundColor(settings.accentColor)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(settings.fontName == font ? .isSelected : [])
                }
            }
        }
    }
}

private struct DeviceBooksSettingsPage: View {
    @ObservedObject var settings = SettingsManager.shared
    @ObservedObject var deviceScanner = DeviceBookScanner.shared
    let onClose: () -> Void

    var body: some View {
        SettingsPageScaffold(title: "Device Books", onClose: onClose) {
            VStack(alignment: .leading, spacing: 10) {
                SettingsCard {
                    HStack {
                        Text("Folder")
                            .font(.custom("EBGaramond-Regular", size: 16))
                            .foregroundColor(settings.textColor)
                        Spacer()
                        Text(deviceScanner.folderName ?? "Not set up")
                            .font(.custom("EBGaramond-Regular", size: 15))
                            .foregroundColor(deviceScanner.hasFolderAccess ? settings.secondaryTextColor : settings.mutedTextColor)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)

                    SettingsDivider()

                    Button {
                        // The folder picker is presented from ContentView, so close the sheet first.
                        onClose()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            NotificationCenter.default.post(name: NSNotification.Name("ShowFolderPicker"), object: nil)
                        }
                    } label: {
                        SettingsActionRow(title: deviceScanner.hasFolderAccess ? "Change Folder" : "Link a Folder",
                                          systemImage: "folder.badge.plus",
                                          color: settings.accentColor)
                    }
                    .buttonStyle(.plain)

                    if deviceScanner.hasFolderAccess {
                        SettingsDivider()
                        Button {
                            deviceScanner.removeFolderAccess()
                        } label: {
                            SettingsActionRow(title: "Remove",
                                              systemImage: "xmark.circle",
                                              color: .red.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                SettingsCaption("Books in this folder show up in your library.")
            }
        }
    }
}

// MARK: - Live preview

/// One word in the current theme, font and size, drawn by the reader's own
/// `WordDisplayView` so the anchor letter stays put while the size changes.
private struct SettingsWordPreview: View {
    @ObservedObject var settings = SettingsManager.shared
    let word: String
    /// Colors the anchor letter (speed reading). Off for normal reading.
    let highlightsAnchor: Bool
    /// Shows Focus Lines and the Dialogue Indicator when they're on.
    let showsReadingAids: Bool

    var body: some View {
        // Same size as the reader's word (portrait), so the preview shows
        // exactly what reading will look like.
        let fontSize = WordDisplayView.fontSize(for: word) * settings.fontSizeMultiplier
        SettingsCard {
            ZStack {
                WordDisplayView(word: word,
                                fontSize: fontSize,
                                fontName: settings.fontName,
                                theme: settings.theme,
                                animate: false,
                                showsFocusLines: showsReadingAids && settings.showORPEmphasisLines,
                                highlightsORP: highlightsAnchor)

                if showsReadingAids && settings.showDialogueIndicator {
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(settings.accentColor.opacity(0.35))
                            .frame(width: 2.5, height: 30)
                            .position(x: geo.size.width * 0.85, y: geo.size.height / 2)
                    }
                }
            }
            // Fixed height, sized for the largest text size (125%) and its
            // focus lines, so dragging the slider never moves the rest of the page.
            .frame(maxWidth: .infinity)
            .frame(height: showsReadingAids ? 140 : 90)
            .clipped()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview: \(word)")
    }
}

// MARK: - Building blocks

private struct SettingsPageScaffold<Content: View>: View {
    @ObservedObject var settings = SettingsManager.shared
    let title: String
    let onClose: () -> Void
    let content: Content

    init(title: String, onClose: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        ZStack {
            settings.backgroundColor
                .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    content
                }
                .padding(20)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                SheetCloseButton(action: onClose)
            }
        }
        .legacyNavigationBarBackground(settings.backgroundColor)
    }
}

private struct SettingsSection<Content: View>: View {
    @ObservedObject var settings = SettingsManager.shared
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Only EBGaramond-Regular is bundled; a Bold name would fall back to SF.
            Text(title)
                .font(.custom("EBGaramond-Regular", size: 18))
                .foregroundColor(settings.secondaryTextColor)
                .padding(.leading, 4)
            content
        }
    }
}

private struct SettingsCard<Content: View>: View {
    @ObservedObject var settings = SettingsManager.shared
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(settings.cardBackgroundColor)
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(settings.cardBorderColor.opacity(0.5), lineWidth: 1)
        )
    }
}

private struct SettingsDivider: View {
    @ObservedObject var settings = SettingsManager.shared

    var body: some View {
        Rectangle()
            .fill(settings.cardBorderColor.opacity(0.3))
            .frame(height: 1)
            .padding(.leading, 16)
    }
}

private struct SettingsCaption: View {
    @ObservedObject var settings = SettingsManager.shared
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.custom("EBGaramond-Regular", size: 14))
            .foregroundColor(settings.mutedTextColor)
            .padding(.horizontal, 4)
    }
}

private struct SettingsToggleRow: View {
    @ObservedObject var settings = SettingsManager.shared
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(title, isOn: $isOn)
            .font(.custom("EBGaramond-Regular", size: 16))
            .foregroundColor(settings.textColor)
            .tint(settings.accentColor)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
    }
}

private struct SettingsPickerRow<PickerContent: View>: View {
    @ObservedObject var settings = SettingsManager.shared
    let title: String
    let maxWidth: CGFloat
    let picker: PickerContent

    init(title: String, maxWidth: CGFloat, @ViewBuilder picker: () -> PickerContent) {
        self.title = title
        self.maxWidth = maxWidth
        self.picker = picker()
    }

    var body: some View {
        HStack {
            Text(title)
                .font(.custom("EBGaramond-Regular", size: 16))
                .foregroundColor(settings.textColor)
            Spacer()
            picker
                .pickerStyle(.segmented)
                .frame(maxWidth: maxWidth)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

private struct SettingsNavigationRow: View {
    @ObservedObject var settings = SettingsManager.shared
    let title: String
    var value: String? = nil
    /// Renders the value in this font (used to show the font's own typeface).
    var valueFont: String = "EBGaramond-Regular"

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.custom("EBGaramond-Regular", size: 16))
                .foregroundColor(settings.textColor)
            Spacer()
            if let value {
                Text(value)
                    .font(ReaderFonts.font(name: valueFont, size: 15))
                    .foregroundColor(settings.secondaryTextColor)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 13))
                .foregroundColor(settings.mutedTextColor)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}

private struct SettingsActionRow: View {
    let title: String
    let systemImage: String
    let color: Color

    var body: some View {
        HStack {
            Text(title)
                .font(.custom("EBGaramond-Regular", size: 16))
            Spacer()
            Image(systemName: systemImage)
        }
        .foregroundColor(color)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}

#Preview {
    SettingsView(sessionMode: .rsvp, previewWord: "examination")
}
