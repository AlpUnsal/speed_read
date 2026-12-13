import SwiftUI
import UIKit
import os

/// Lets a horizontal row inside the paged tab TabView hand a rightward swipe
/// to the pages when the row is already at its start: the page follows the
/// finger to the previous tab like a swipe anywhere else, and can be let go
/// halfway to cancel. Otherwise the row scrolls as usual — leftward always,
/// rightward while it isn't at its start.
///
/// Put it in the `.background` of the row's scroll CONTENT (inside the
/// ScrollView), so walking up from it reaches the row's own scroll view.
///
/// How: a pan recognizer on the row that only begins for a mostly-horizontal
/// rightward drag at the row's start. While it decides, the row's pan and the
/// list's pan wait for it; once it begins, the row's pan is cancelled. UIKit
/// won't hand a drag that started in a nested scroll view to the pager's own
/// pan, so this one moves the pages itself, the same way scrubbing the tab
/// bar does, then settles on a whole page.
struct CarouselPagerHandoff: UIViewRepresentable {
    /// Called when a swipe commits to the previous page, to update the
    /// TabView's selection (the pages are already there).
    var onCommit: () -> Void

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.onCommit = onCommit
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onCommit: onCommit) }

    /// Finds its row whenever it lands in a window or gets laid out — the row
    /// may not exist yet (or may be swapped by SwiftUI) at the first update.
    final class AnchorView: UIView {
        weak var coordinator: Coordinator?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard window != nil, let coordinator else { return }
            // The first scroll view above is the row's own (this view sits
            // inside the row's content).
            var current = superview
            while let candidate = current {
                if let scrollView = candidate as? UIScrollView {
                    if !scrollView.isPagingEnabled { coordinator.attach(to: scrollView) }
                    return
                }
                current = candidate.superview
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onCommit: () -> Void
        private weak var row: UIScrollView?
        private weak var pager: UIScrollView?
        private var handoff: UIPanGestureRecognizer?
        private var startX: CGFloat = 0

        #if DEBUG
        private static let log = Logger(subsystem: "com.alpunsal.axilo", category: "PagerHandoff")
        #endif

        init(onCommit: @escaping () -> Void) {
            self.onCommit = onCommit
        }

        func attach(to scrollView: UIScrollView) {
            guard row !== scrollView else { return }
            detach()
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handle))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            scrollView.addGestureRecognizer(pan)
            row = scrollView
            handoff = pan
        }

        func detach() {
            if let handoff { handoff.view?.removeGestureRecognizer(handoff) }
            handoff = nil
            row = nil
        }

        // MARK: Deciding

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === handoff else { return true }
            guard let row, let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let pager = Self.pager(above: row), pager.bounds.width > 0 else { return false }
            let width = pager.bounds.width
            let page = (pager.contentOffset.x / width).rounded()
            // The pages must be resting on a page that has one before it —
            // not mid-swipe or mid-animation from a tab tap.
            let onPage = abs(pager.contentOffset.x - page * width) < 1 && page >= 1
            // (isTracking is true for any finger down, this one included.)
            let pagerIdle = !pager.isDragging && !pager.isDecelerating && displayLink == nil
            // The row at its start: never scrolled, or brought all the way back.
            let atStart = row.contentOffset.x <= -row.adjustedContentInset.left + 1 && !row.isDecelerating
            // Direction from how far the finger has gone (steadier than the
            // first velocity sample); mostly horizontal and rightward.
            let t = pan.translation(in: row)
            let v = pan.velocity(in: row)
            let dx = abs(t.x) + abs(t.y) > 2 ? t.x : v.x
            let dy = abs(t.x) + abs(t.y) > 2 ? t.y : v.y
            let rightward = dx > 0 && abs(dx) > abs(dy)
            let begin = onPage && pagerIdle && atStart && rightward
            #if DEBUG
            Self.log.debug("HANDOFF decide begin=\(begin) onPage=\(onPage) idle=\(pagerIdle) atStart=\(atStart) rowX=\(row.contentOffset.x) t=(\(t.x),\(t.y))")
            #endif
            if begin { self.pager = pager }
            return begin
        }

        /// The row's and the list's pans wait for this one to decide, so they
        /// can't start first and steal the swipe.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let row, other is UIPanGestureRecognizer, let otherView = other.view else { return false }
            if other === row.panGestureRecognizer { return true }
            // Scroll views between the row and the pages (the vertical list).
            if let scrollView = otherView as? UIScrollView, !scrollView.isPagingEnabled,
               row.isDescendant(of: scrollView), other === scrollView.panGestureRecognizer {
                return true
            }
            return false
        }

        /// Runs alongside the row's own pan only (which it cancels on
        /// beginning), in case that one began in the same instant.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other === row?.panGestureRecognizer
        }

        // MARK: Dragging

        @objc private func handle(_ pan: UIPanGestureRecognizer) {
            guard let pager, pager.bounds.width > 0 else { return }
            let width = pager.bounds.width
            switch pan.state {
            case .began:
                stopSettling()
                startX = (pager.contentOffset.x / width).rounded() * width
                lastTranslation = 0
                lastMove = CACurrentMediaTime()
                PagerProgress.externalDrag = true
                // Make sure the row itself stays put.
                if let row {
                    row.panGestureRecognizer.isEnabled = false
                    row.panGestureRecognizer.isEnabled = true
                    if row.contentOffset.x < -row.adjustedContentInset.left {
                        row.contentOffset.x = -row.adjustedContentInset.left
                    }
                }
            case .changed:
                let dx = max(0, pan.translation(in: pager).x)
                if dx != lastTranslation {
                    lastTranslation = dx
                    lastMove = CACurrentMediaTime()
                }
                let x = max(0, max(startX - width, startX - dx))
                pager.setContentOffset(CGPoint(x: x, y: pager.contentOffset.y), animated: false)
            default:
                let progress = (startX - pager.contentOffset.x) / width
                // A finger that stopped before lifting has no speed, whatever
                // the recognizer last measured.
                let paused = CACurrentMediaTime() - lastMove > 0.1
                let velocity = paused ? 0 : pan.velocity(in: pager).x
                // Like the system pager: a flick decides by direction,
                // a slow drag by whether it got past halfway.
                let commit = pan.state == .ended && startX >= width
                    && (velocity > 150 || (velocity > -150 && progress > 0.5))
                #if DEBUG
                Self.log.debug("HANDOFF end commit=\(commit) progress=\(progress) v=\(velocity)")
                #endif
                settle(pager, to: commit ? startX - width : startX,
                       velocity: -velocity, commit: commit)
            }
        }

        // MARK: Settling

        private var displayLink: CADisplayLink?
        private var settleTarget: CGFloat = 0
        private var settleVelocity: CGFloat = 0
        private var settleCommit = false
        private var lastFrame: CFTimeInterval = 0
        private var lastTranslation: CGFloat = 0
        private var lastMove: CFTimeInterval = 0
        private var settlePosition: CGFloat = 0
        private var settleStart: CFTimeInterval = 0

        /// Glides the pages to `target` frame by frame (a critically damped
        /// spring carrying the finger's speed), so the tab bar highlight,
        /// which follows the page offset, glides along with it. The
        /// selection only changes once the pages have arrived.
        private func settle(_ pager: UIScrollView, to target: CGFloat, velocity: CGFloat, commit: Bool) {
            stopSettling()
            settleTarget = target
            settlePosition = pager.contentOffset.x
            settleVelocity = velocity
            settleCommit = commit
            settleStart = CACurrentMediaTime()
            lastFrame = settleStart
            let link = CADisplayLink(target: self, selector: #selector(step))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        @objc private func step(_ link: CADisplayLink) {
            guard let pager else { finishSettling(); return }
            // A finger grabbed the pages mid-glide: let the pager's own
            // swipe take over from here instead of fighting it.
            if pager.isDragging {
                stopSettling()
                settleCommit = false
                PagerProgress.externalDrag = false
                return
            }
            let now = CACurrentMediaTime()
            let dt = min(max(now - lastFrame, 1.0 / 240), 1.0 / 30)
            lastFrame = now
            let stiffness: CGFloat = 300
            let damping = 2 * stiffness.squareRoot()
            // Integrate our own position: the scroll view rounds its offset
            // to whole pixels, so reading it back would stall the spring a
            // fraction of a pixel from the target — forever.
            let force = -stiffness * (settlePosition - settleTarget) - damping * settleVelocity
            settleVelocity += force * dt
            settlePosition += settleVelocity * dt
            let arrived = abs(settlePosition - settleTarget) < 0.5 && abs(settleVelocity) < 40
            // Hard stop as a safety net: never hold the pages longer than this.
            if arrived || now - settleStart > 0.8 {
                finishSettling()
                return
            }
            pager.setContentOffset(CGPoint(x: settlePosition, y: pager.contentOffset.y), animated: false)
        }

        /// Always lands exactly on the target page and always hands the
        /// selection over, even if interrupted, so the pages and the tab
        /// bar can't disagree.
        private func finishSettling() {
            stopSettling()
            #if DEBUG
            Self.log.debug("HANDOFF finish commit=\(self.settleCommit) after \(CACurrentMediaTime() - self.settleStart)s")
            #endif
            let commit = settleCommit
            settleCommit = false
            PagerProgress.externalDrag = false
            if let pager {
                // Setting the offset (even to the same value) also notifies
                // the tab bar, which then lets go of the page position.
                pager.contentOffset.x = settleTarget
                // Tell the TabView the pages came to rest, as after a normal
                // swipe, so it takes the page it's on as current. Without
                // this it still believes it's on the old page, and tapping
                // that page's tab later does nothing.
                pager.delegate?.scrollViewDidEndDecelerating?(pager)
            }
            if commit { onCommit() }
        }

        private func stopSettling() {
            displayLink?.invalidate()
            displayLink = nil
        }

        private static func pager(above view: UIView) -> UIScrollView? {
            var current = view.superview
            while let candidate = current {
                if let scrollView = candidate as? UIScrollView, scrollView.isPagingEnabled {
                    return scrollView
                }
                current = candidate.superview
            }
            return nil
        }
    }
}
