import SwiftUI

/// Floating tab bar: a pill of three tabs with a separate + (import) button
/// beside it. On iOS 26 both are real Liquid Glass sharing one
/// `GlassEffectContainer` (so they blend/refract together like the system
/// tab bar + search button); earlier systems get a material fallback.
///
/// Like the system iOS 26 tab bar, the selection highlight can be dragged:
/// press anywhere on the pill and slide, the highlight follows the finger
/// (stretching a little past the ends), and the tab under the finger is
/// selected on release. A plain tap selects the tapped tab.
struct CustomTabBar: View {
    @Binding var selectedTab: Int
    @Binding var showDocumentPicker: Bool
    /// Live pager position while the user swipes between pages.
    @ObservedObject var pager: PagerProgress
    var onTabSelected: (() -> Void)? = nil
    @ObservedObject var settings = SettingsManager.shared

    private let icons = ["books.vertical.fill", "house.fill", "magnifyingglass"]
    private let titles = ["Library", "Home", "Explore"]

    /// Matches the system iOS 26 tab bar height.
    private let barHeight: CGFloat = 62
    /// Gap between the pill edge and the highlight.
    private let pillInset: CGFloat = 4

    @State private var pillWidth: CGFloat = 0
    /// Finger x (pill coordinates) once a drag has started; nil otherwise.
    @State private var dragX: CGFloat? = nil
    /// Tab under the finger while touching the pill.
    @State private var hoveredTab: Int? = nil

    private let selectionHaptic = UISelectionFeedbackGenerator()

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        tabPill
                            .glassEffect(.regular.interactive(), in: .capsule)
                        importButton
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    tabPill
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(settings.cardBorderColor.opacity(0.5), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.12), radius: 10, y: 5)
                    importButton
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(settings.cardBorderColor.opacity(0.5), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.12), radius: 10, y: 5)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    // MARK: - Geometry

    private var isDragging: Bool { dragX != nil }

    private var tabWidth: CGFloat {
        max(0, (pillWidth - pillInset * 2) / CGFloat(icons.count))
    }

    private func tabIndex(at x: CGFloat) -> Int {
        guard tabWidth > 0 else { return selectedTab }
        let raw = Int(((x - pillInset) / tabWidth).rounded(.down))
        return min(icons.count - 1, max(0, raw))
    }

    /// Highlight frame (leading x, width). Follows the finger while
    /// dragging on the pill, or the page position while swiping between
    /// pages, rubber-banding when pulled past either end.
    private var highlightFrame: (x: CGFloat, width: CGFloat) {
        guard tabWidth > 0 else { return (pillInset, 0) }
        let target: CGFloat
        if let dragX {
            target = dragX
        } else if let progress = pager.progress {
            target = pillInset + tabWidth * (progress + 0.5)
        } else {
            return (pillInset + tabWidth * CGFloat(selectedTab), tabWidth)
        }
        let dragX = target
        let minCenter = pillInset + tabWidth / 2
        let maxCenter = pillWidth - pillInset - tabWidth / 2
        let center = min(max(dragX, minCenter), maxCenter)
        let overshoot = dragX - center
        let stretch = min(abs(overshoot) * 0.25, 8)
        let width = tabWidth + stretch
        // Stretch toward the side being pulled, staying inside the pill.
        let leading = overshoot < 0 ? center - tabWidth / 2 - stretch : center - tabWidth / 2
        return (min(max(leading, pillInset - stretch * 0.5), pillWidth - pillInset - width + stretch * 0.5), width)
    }

    // MARK: - Pieces

    private var tabPill: some View {
        let frame = highlightFrame
        let pagerTab = pager.progress.map { min(icons.count - 1, max(0, Int($0.rounded()))) }
        let shownTab = hoveredTab ?? pagerTab ?? selectedTab

        return ZStack(alignment: .leading) {
            // Selection platter, like the system tab bar's.
            Capsule()
                .fill(settings.textColor.opacity(isDragging ? 0.13 : 0.09))
                .frame(width: frame.width, height: barHeight - pillInset * 2)
                .scaleEffect(isDragging ? 1.06 : 1)
                .offset(x: frame.x)

            HStack(spacing: 0) {
                ForEach(icons.indices, id: \.self) { index in
                    tabLabel(index, highlighted: index == shownTab)
                }
            }
            .padding(.horizontal, pillInset)
        }
        .frame(height: barHeight)
        .contentShape(Capsule())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            pillWidth = width
        }
        .gesture(pillGesture)
    }

    private var pillGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                let index = tabIndex(at: value.location.x)
                if hoveredTab == nil {
                    selectionHaptic.prepare()
                } else if index != hoveredTab {
                    selectionHaptic.selectionChanged()
                }
                // A short wiggle is still a tap; past that the highlight
                // detaches from its tab and follows the finger.
                if isDragging || abs(value.translation.width) > 6 {
                    withAnimation(.interactiveSpring(response: 0.22, dampingFraction: 0.82)) {
                        dragX = value.location.x
                        hoveredTab = index
                    }
                    // Pages follow the finger as it slides along the pill.
                    pager.scrub(to: pageProgress(at: value.location.x))
                } else {
                    hoveredTab = index
                }
            }
            .onEnded { value in
                select(tabIndex(at: value.location.x), wasDrag: isDragging)
            }
    }

    /// Fractional page for a finger position: tab centres map to whole pages.
    private func pageProgress(at x: CGFloat) -> CGFloat {
        guard tabWidth > 0 else { return CGFloat(selectedTab) }
        let raw = (x - pillInset) / tabWidth - 0.5
        return min(max(raw, 0), CGFloat(icons.count - 1))
    }

    private func select(_ index: Int, wasDrag: Bool = false) {
        onTabSelected?()
        if wasDrag {
            pager.settle(on: index)
        }
        if index == 2 && selectedTab == 2 && !wasDrag {
            NotificationCenter.default.post(name: NSNotification.Name("ResetExploreView"), object: nil)
        }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.74)) {
            selectedTab = index
            dragX = nil
            hoveredTab = nil
        }
    }

    private func tabLabel(_ index: Int, highlighted: Bool) -> some View {
        VStack(spacing: 1) {
            Image(systemName: icons[index])
                .font(.system(size: 19, weight: .regular))
                .frame(height: 24)
            Text(titles[index])
                .font(.custom("EBGaramond-Regular", size: 11))
        }
        .foregroundStyle(highlighted ? settings.accentColor : settings.textColor)
        .scaleEffect(highlighted && isDragging ? 1.08 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(titles[index])
        .accessibilityAddTraits(selectedTab == index ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select(index) }
    }

    private var importButton: some View {
        Button {
            showDocumentPicker = true
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 21, weight: .regular))
                .foregroundStyle(settings.textColor)
                .frame(width: barHeight, height: barHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Import document")
    }
}
