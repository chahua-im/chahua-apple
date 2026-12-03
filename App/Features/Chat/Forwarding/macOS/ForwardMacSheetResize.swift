#if os(macOS)
    import AppKit
    import SwiftUI

    // SwiftUI can leave the native sheet at its initial height even with
    // fitted presentation sizing. Resize only the attached AppKit sheet.
    struct ForwardMacSheetResize: NSViewRepresentable {
        let height: CGFloat
        let animated: Bool

        func makeNSView(context: Context) -> Probe { Probe() }

        func updateNSView(_ view: Probe, context: Context) {
            view.height = height
            view.animated = animated
            view.scheduleResize()
        }

        final class Probe: NSView {
            var height: CGFloat = 0
            var animated = false
            private var appliedHeight: CGFloat?
            private var scheduled = false

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                appliedHeight = nil
                scheduleResize()
            }

            func scheduleResize() {
                guard !scheduled, window != nil else { return }
                scheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    scheduled = false
                    guard let window, window.sheetParent != nil,
                        let size = window.contentView?.bounds.size, appliedHeight != height
                    else { return }
                    appliedHeight = height
                    guard abs(size.height - height) > 0.5 else { return }
                    guard animated else {
                        window.setContentSize(NSSize(width: size.width, height: height))
                        return
                    }
                    var frame = window.frameRect(
                        forContentRect: NSRect(
                            origin: .zero, size: CGSize(width: size.width, height: height)))
                    frame.origin.x = window.frame.minX
                    frame.origin.y = window.frame.maxY - frame.height
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = ForwardSheetLayout.transitionDuration
                        context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                        window.animator().setFrame(frame, display: true)
                    }
                }
            }
        }
    }
#endif
