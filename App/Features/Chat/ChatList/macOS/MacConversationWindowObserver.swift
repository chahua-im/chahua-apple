#if os(macOS)
    import AppKit
    import SwiftUI

    /// SwiftUI does not expose native full-screen transitions in its view environment.
    /// Observe only the window that owns this marker, including when it is reattached.
    struct NativeConversationWindowObserver: NSViewRepresentable {
        let onChange: (ConversationWindowMode) -> Void

        func makeNSView(context: Context) -> Marker { Marker(onChange: onChange) }
        func updateNSView(_ view: Marker, context: Context) {}

        final class Marker: NSView {
            private let onChange: (ConversationWindowMode) -> Void
            private var reportedMode: ConversationWindowMode?

            init(onChange: @escaping (ConversationWindowMode) -> Void) {
                self.onChange = onChange
                super.init(frame: .zero)
            }

            required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

            override func viewWillMove(toWindow newWindow: NSWindow?) {
                super.viewWillMove(toWindow: newWindow)
                NotificationCenter.default.removeObserver(self)
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard let window else { return }
                let center = NotificationCenter.default
                center.addObserver(
                    self, selector: #selector(updateMode),
                    name: NSWindow.didEnterFullScreenNotification, object: window)
                center.addObserver(
                    self, selector: #selector(updateMode),
                    name: NSWindow.didExitFullScreenNotification, object: window)
                updateMode()
            }

            @objc private func updateMode() {
                // Attachment can occur inside a SwiftUI view update.
                DispatchQueue.main.async { [weak self] in
                    guard let self, let window else { return }
                    let mode: ConversationWindowMode =
                        window.styleMask.contains(.fullScreen) ? .fullScreen : .windowed
                    guard mode != reportedMode else { return }
                    reportedMode = mode
                    onChange(mode)
                }
            }
        }
    }
#endif
