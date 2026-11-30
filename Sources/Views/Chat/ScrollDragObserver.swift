import SwiftUI
import UIKit

/// Reads the enclosing `UIScrollView` directly: whether the reader's finger is driving it (dragging or flinging)
/// and whether it rests near the end of its content. SwiftUI on iOS 17 has no scroll-phase API, geometry
/// preferences inside scroll content are not re-sent while scrolling, and a `DragGesture` competes with the pan.
struct ScrollDragObserver: UIViewRepresentable {
    /// Distance from the end of the content within which the scroll view counts as at the bottom.
    var nearBottomDistance: CGFloat = 48
    var onUserScrollingChange: (_ isUserScrolling: Bool, _ isNearBottom: Bool) -> Void
    var onNearBottomChange: (_ isNearBottom: Bool) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        update(view)
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        update(uiView)
    }

    private func update(_ view: ProbeView) {
        view.nearBottomDistance = nearBottomDistance
        view.onUserScrollingChange = onUserScrollingChange
        view.onNearBottomChange = onNearBottomChange
    }

    final class ProbeView: UIView {
        var nearBottomDistance: CGFloat = 48
        var onUserScrollingChange: ((Bool, Bool) -> Void)?
        var onNearBottomChange: ((Bool) -> Void)?
        private weak var scrollView: UIScrollView?
        private var observations: [NSKeyValueObservation] = []
        private var decelerationLink: CADisplayLink?
        private var isUserScrolling = false
        private var isNearBottom = true

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                stopDecelerationLink()
                return
            }
            guard scrollView == nil else { return }
            // The probe sits in the scroll content's background, so the nearest scroll view ancestor is the transcript.
            var candidate = superview
            while let view = candidate, !(view is UIScrollView) { candidate = view.superview }
            guard let found = candidate as? UIScrollView else { return }
            scrollView = found
            found.panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
            let refresh: (UIScrollView, Any) -> Void = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.refreshNearBottom() }
            }
            observations = [
                found.observe(\.contentOffset, options: [.new], changeHandler: refresh),
                found.observe(\.contentSize, options: [.new], changeHandler: refresh),
                found.observe(\.bounds, options: [.new], changeHandler: refresh)
            ]
            refreshNearBottom()
        }

        deinit {
            decelerationLink?.invalidate()
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(handlePan(_:)))
        }

        private var distanceFromBottom: CGFloat {
            guard let scrollView else { return 0 }
            let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height - scrollView.adjustedContentInset.bottom
            return scrollView.contentSize.height - visibleBottom
        }

        private func refreshNearBottom() {
            let near = distanceFromBottom <= nearBottomDistance
            guard near != isNearBottom else { return }
            isNearBottom = near
            onNearBottomChange?(near)
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began, .changed:
                stopDecelerationLink()
                report(true)
            default:
                // A fling keeps moving after the finger lifts; the reader still owns the position until it stops.
                if scrollView?.isDecelerating == true {
                    startDecelerationLink()
                } else {
                    report(false)
                }
            }
        }

        private func startDecelerationLink() {
            guard decelerationLink == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(checkDeceleration))
            link.add(to: .main, forMode: .common)
            decelerationLink = link
        }

        private func stopDecelerationLink() {
            decelerationLink?.invalidate()
            decelerationLink = nil
        }

        @objc private func checkDeceleration() {
            guard scrollView?.isDecelerating != true else { return }
            stopDecelerationLink()
            report(false)
        }

        private func report(_ active: Bool) {
            guard active != isUserScrolling else { return }
            isUserScrolling = active
            refreshNearBottom()
            onUserScrollingChange?(active, isNearBottom)
        }
    }
}
