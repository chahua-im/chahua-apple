#if os(iOS)
    import SwiftUI
    import UIKit

    // SwiftUI List on iOS 17 does not expose pull distance. KVO and a passive pan
    // target preserve UIKit's own List delegate, row swipes, and scroll gestures.
    struct ConversationListScrollMarker: UIViewRepresentable {
        let scope: ConversationListScrollScope
        var keepsScopeAlive = false

        func makeUIView(context: Context) -> MarkerView {
            MarkerView(scope: scope, keepsScopeAlive: keepsScopeAlive)
        }

        func updateUIView(_ view: MarkerView, context: Context) { view.resolve() }

        static func dismantleUIView(_ view: MarkerView, coordinator: ()) {
            view.detach()
        }

        final class MarkerView: UIView {
            let scope: ConversationListScrollScope
            let keepsScopeAlive: Bool
            private var detached = false
            private var resolutionQueued = false

            init(scope: ConversationListScrollScope, keepsScopeAlive: Bool) {
                self.scope = scope
                self.keepsScopeAlive = keepsScopeAlive
                super.init(frame: .zero)
                isUserInteractionEnabled = false
            }

            required init?(coder: NSCoder) { nil }
            override func didMoveToWindow() {
                super.didMoveToWindow()
                resolve()
            }
            override func didMoveToSuperview() {
                super.didMoveToSuperview()
                resolve()
            }
            override func layoutSubviews() {
                super.layoutSubviews()
                resolve()
            }

            func resolve() {
                guard !detached, !resolutionQueued else { return }
                resolutionQueued = true
                // Resolving a List ancestor can install KVO while SwiftUI is
                // laying it out. Native/model handoffs belong to the next turn.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    resolutionQueued = false
                    guard !detached else { return }
                    resolveNow()
                }
            }

            func detach() {
                detached = true
                if keepsScopeAlive { scope.detachAfterViewUpdate() }
            }

            private func resolveNow() {
                if keepsScopeAlive { return }
                guard window != nil else { return }
                var ancestor = superview
                while let view = ancestor {
                    if let scroll = view as? UIScrollView {
                        if (scope.driver as? IOSConversationListScrollDriver)?.scrollView !== scroll
                        {
                            scope.attach(
                                IOSConversationListScrollDriver(scrollView: scroll, scope: scope))
                        }
                        return
                    }
                    ancestor = view.superview
                }
            }
        }
    }

    @MainActor
    private final class IOSConversationListScrollDriver: NSObject, ConversationListScrollDriver {
        weak var scrollView: UIScrollView?
        private var generation = 0
        private var pendingOffset: CGFloat?
        private weak var scope: ConversationListScrollScope?
        private var offsetObservation: NSKeyValueObservation?
        private var lastReportedScrollState: Bool?

        var restorationOffset: CGFloat { pendingOffset ?? max(0, offset) }

        var offset: CGFloat {
            guard let scrollView else { return 0 }
            return scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        }

        init(scrollView: UIScrollView, scope: ConversationListScrollScope) {
            self.scrollView = scrollView
            self.scope = scope
            super.init()
            offsetObservation = scrollView.observe(\.contentOffset, options: [.new]) {
                [weak self] scrollView, _ in
                MainActor.assumeIsolated {
                    if ScrollPerformanceTrace.isRequested,
                        scrollView.isDragging || scrollView.isDecelerating
                    {
                        ScrollPerformanceTrace.event("List.ScrollOffset")
                    }
                    self?.updateHeaderScrollState()
                }
            }
            updateHeaderScrollState()
        }

        private func updateHeaderScrollState() {
            // Keep the native pull gesture, but draw its feedback below the
            // floating header rather than inside the obscured scroll inset.
            if let refreshControl = scrollView?.refreshControl, refreshControl.tintColor != .clear {
                refreshControl.tintColor = .clear
            }
            // The adjusted inset includes the space reserved above the first row.
            // Pull-down bounce is negative and must not turn on the material.
            let hasScrolled = offset > 0.5
            guard hasScrolled != lastReportedScrollState else { return }
            lastReportedScrollState = hasScrolled
            DispatchQueue.main.async { [weak self] in
                guard let self, let scope, scope.driver === self,
                    hasScrolled == lastReportedScrollState
                else { return }
                scope.hasScrolledBehindHeader = hasScrolled
            }
        }

        func restore(offset: CGFloat) {
            generation += 1
            pendingOffset = offset
            let expected = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == expected, let scrollView else { return }
                scrollView.layoutIfNeeded()
                let minimum = -scrollView.adjustedContentInset.top
                let maximum = max(
                    minimum,
                    scrollView.contentSize.height - scrollView.bounds.height
                        + scrollView.adjustedContentInset.bottom)
                scrollView.setContentOffset(
                    CGPoint(
                        x: scrollView.contentOffset.x,
                        y: min(maximum, max(minimum, offset + minimum))), animated: false)
                pendingOffset = nil
                updateHeaderScrollState()
            }
        }

        func detach() {
            generation += 1
            pendingOffset = nil
            offsetObservation?.invalidate()
            offsetObservation = nil
            scrollView = nil
        }
    }
#endif
