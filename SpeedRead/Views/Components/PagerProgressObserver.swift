import SwiftUI
import UIKit

/// Live position of the paged tab TabView while the user swipes it, so the
/// tab bar highlight can slide along with the finger instead of jumping
/// once the page settles.
final class PagerProgress: ObservableObject {
    /// Fractional page index (0 = first tab) during a user-driven swipe;
    /// nil when the pager is at rest or being moved programmatically.
    @Published var progress: CGFloat? = nil

    /// The UIKit paging scroll view backing the TabView (set by the observer).
    weak var scrollView: UIScrollView?

    /// True while something other than the pager's own pan moves the pages
    /// under the user's finger (CarouselPagerHandoff), so the tab bar
    /// follows it like a normal swipe.
    static var externalDrag = false

    /// Moves the pages directly to a fractional page index, so dragging on
    /// the tab bar pill scrubs the pages along with the finger.
    func scrub(to page: CGFloat) {
        guard let scrollView, scrollView.bounds.width > 0 else { return }
        let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        let x = min(max(page * scrollView.bounds.width, 0), maxX)
        scrollView.setContentOffset(CGPoint(x: x, y: scrollView.contentOffset.y), animated: false)
    }

    /// Glides the pages to a whole page after a scrub ends. Needed even when
    /// the selection doesn't change (dragged away and back), since SwiftUI
    /// only scrolls the pager when the selection changes.
    func settle(on page: Int) {
        guard let scrollView, scrollView.bounds.width > 0 else { return }
        let target = CGPoint(x: CGFloat(page) * scrollView.bounds.width, y: scrollView.contentOffset.y)
        guard scrollView.contentOffset != target else { return }
        UIView.animate(
            withDuration: 0.42, delay: 0,
            usingSpringWithDamping: 0.88, initialSpringVelocity: 0,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            scrollView.contentOffset = target
        }
    }
}

/// Invisible helper placed behind the paged TabView. Finds the UIKit paging
/// scroll view backing it and mirrors its content offset into
/// `PagerProgress`. Hold `PagerProgress` in a plain `@State` in the parent
/// (not `@StateObject`) so per-frame updates only re-render the tab bar.
struct PagerProgressObserver: UIViewRepresentable {
    let pager: PagerProgress

    func makeCoordinator() -> Coordinator { Coordinator(pager: pager) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.scrollView == nil else { return }
        DispatchQueue.main.async { coordinator.attach(from: uiView) }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator {
        let pager: PagerProgress
        weak var scrollView: UIScrollView?
        private var observation: NSKeyValueObservation?
        private var settleCheck: DispatchWorkItem?

        init(pager: PagerProgress) {
            self.pager = pager
        }

        func attach(from view: UIView) {
            guard scrollView == nil, let window = view.window,
                  let pagerView = Self.findPager(in: window) else { return }
            scrollView = pagerView
            pager.scrollView = pagerView
            // No rubber-band past the first or last tab: there's nothing
            // there, and on Explore (the last page) it let a leftward swipe
            // drag the whole page off to the side.
            pagerView.bounces = false
            observation = pagerView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
                DispatchQueue.main.async { self?.update(scrollView) }
            }
        }

        func detach() {
            if pager.scrollView === scrollView { pager.scrollView = nil }
            observation?.invalidate()
            observation = nil
            settleCheck?.cancel()
            if pager.progress != nil { pager.progress = nil }
        }

        private func update(_ scrollView: UIScrollView) {
            let width = scrollView.bounds.width
            guard width > 0 else { return }
            // Only follow the user's own swipe (finger down or coasting).
            // Programmatic scrolls from tapping a tab are animated by the
            // tab bar itself.
            let userDriven = scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
                || PagerProgress.externalDrag
            if userDriven {
                let value = scrollView.contentOffset.x / width
                if pager.progress != value { pager.progress = value }
                // The final offset change can arrive while the scroll view
                // still reports decelerating, so re-check shortly after.
                settleCheck?.cancel()
                let check = DispatchWorkItem { [weak self, weak scrollView] in
                    guard let self, let scrollView else { return }
                    self.update(scrollView)
                }
                settleCheck = check
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: check)
            } else if pager.progress != nil {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    pager.progress = nil
                }
            }
        }

        private static func findPager(in view: UIView) -> UIScrollView? {
            if let scrollView = view as? UIScrollView, scrollView.isPagingEnabled {
                return scrollView
            }
            for subview in view.subviews {
                if let found = findPager(in: subview) { return found }
            }
            return nil
        }
    }
}
