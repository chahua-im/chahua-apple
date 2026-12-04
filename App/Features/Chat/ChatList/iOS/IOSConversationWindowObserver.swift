#if os(iOS)
    import SwiftUI
    import UIKit

    extension ConversationWindowMode {
        static func iPad(scene: CGSize, display: CGSize, pixel: CGFloat) -> Self {
            // Display and scene coordinate spaces can have opposite orientations.
            let sceneSides = (min(scene.width, scene.height), max(scene.width, scene.height))
            let displaySides = (
                min(display.width, display.height), max(display.width, display.height)
            )
            return abs(sceneSides.0 - displaySides.0) <= pixel
                && abs(sceneSides.1 - displaySides.1) <= pixel
                ? .fullScreen : .windowed
        }
    }

    /// SwiftUI size classes cannot tell a full-screen iPad scene from a large window.
    /// Observe the enclosing UIKit scene, not the sidebar width or the main display.
    struct NativeConversationWindowObserver: UIViewRepresentable {
        let onChange: (ConversationWindowMode) -> Void

        func makeUIView(context: Context) -> Marker { Marker(onChange: onChange) }
        func updateUIView(_ view: Marker, context: Context) {}

        final class Marker: UIView {
            private let onChange: (ConversationWindowMode) -> Void
            private var reportedMode: ConversationWindowMode?
            private var updatePending = false

            init(onChange: @escaping (ConversationWindowMode) -> Void) {
                self.onChange = onChange
                super.init(frame: .zero)
                isUserInteractionEnabled = false
            }

            required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

            override func didMoveToWindow() {
                super.didMoveToWindow()
                updateMode()
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                updateMode()
            }

            override func safeAreaInsetsDidChange() {
                super.safeAreaInsetsDidChange()
                updateMode()
            }

            private func updateMode() {
                guard traitCollection.userInterfaceIdiom == .pad, !updatePending else { return }
                updatePending = true
                // Layout and attachment can occur inside a SwiftUI view update.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    updatePending = false
                    guard let scene = window?.windowScene else { return }
                    let size: CGSize
                    if #available(iOS 26, *) {
                        size = scene.effectiveGeometry.coordinateSpace.bounds.size
                    } else {
                        size = scene.coordinateSpace.bounds.size
                    }
                    guard size.width > 0, size.height > 0 else { return }
                    let mode = ConversationWindowMode.iPad(
                        scene: size, display: scene.screen.coordinateSpace.bounds.size,
                        pixel: 1 / scene.screen.scale)
                    guard mode != reportedMode else { return }
                    reportedMode = mode
                    onChange(mode)
                }
            }
        }
    }
#endif
