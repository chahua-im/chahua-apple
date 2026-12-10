#if os(iOS)
    import SwiftUI
    import UIKit

    struct ChatComposerFocusPreference: PreferenceKey {
        static let defaultValue = false

        static func reduce(value: inout Bool, nextValue: () -> Bool) {
            value = value || nextValue()
        }
    }

    extension EnvironmentValues {
        @Entry fileprivate var ignoresFloatingChatKeyboard = false

        /// Edge-to-edge chat surfaces must expand into both regions when the shell
        /// ignores the floating keyboard. Expanding into only the container region
        /// then stops at the home-indicator boundary.
        var chatSurfaceSafeArea: SafeAreaRegions {
            ignoresFloatingChatKeyboard ? .all : .container
        }
    }

    /// NavigationStack hosts its content separately and adds its own keyboard
    /// safe area. Apply the shell's policy inside each navigation destination too.
    struct ChatKeyboardSafeArea: ViewModifier {
        @Environment(\.ignoresFloatingChatKeyboard) private var ignoresKeyboard

        func body(content: Content) -> some View {
            content.ignoresSafeArea(.keyboard, edges: ignoresKeyboard ? .all : [])
        }
    }

    /// Apply above the shell's first geometry reader so a floating keyboard cannot
    /// shrink the proposal before it reaches the conversation.
    struct ChatComposerKeyboardLayout: ViewModifier {
        @State private var composerFocused = false
        @State private var hasDockedKeyboard = false

        func body(content: Content) -> some View {
            if UIDevice.current.userInterfaceIdiom == .pad {
                content
                    // Let SwiftUI keep its layout and dismissal animation for a docked
                    // keyboard. Only opt out while the chat composer owns focus.
                    .modifier(ChatKeyboardSafeArea())
                    .environment(
                        \.ignoresFloatingChatKeyboard, composerFocused && !hasDockedKeyboard
                    )
                    .background {
                        DockedKeyboardProbe { hasDockedKeyboard = $0 }
                            // Measure the full window, not the content reduced by avoidance.
                            .ignoresSafeArea(edges: .bottom)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .onPreferenceChange(ChatComposerFocusPreference.self) { composerFocused = $0 }
            } else {
                content
            }
        }
    }

    // The default guide ignores floating keyboards. Measure its occupied height,
    // not its position in a view that SwiftUI may be moving during keyboard layout.
    private struct DockedKeyboardProbe: UIViewRepresentable {
        let onDockedChange: (Bool) -> Void

        func makeUIView(context: Context) -> KeyboardView { KeyboardView() }

        func updateUIView(_ view: KeyboardView, context: Context) {
            view.onDockedChange = onDockedChange
        }

        final class KeyboardView: UIView {
            var onDockedChange: ((Bool) -> Void)?
            private let marker = UIView()
            private var isDocked = false

            init() {
                super.init(frame: .zero)
                keyboardLayoutGuide.usesBottomSafeArea = false
                marker.translatesAutoresizingMaskIntoConstraints = false
                addSubview(marker)
                NSLayoutConstraint.activate([
                    marker.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
                    marker.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.bottomAnchor),
                    marker.leadingAnchor.constraint(equalTo: keyboardLayoutGuide.leadingAnchor),
                    marker.trailingAnchor.constraint(equalTo: keyboardLayoutGuide.trailingAnchor),
                ])
            }

            required init?(coder: NSCoder) { nil }

            override func layoutSubviews() {
                super.layoutSubviews()
                guard window != nil else { return }
                let next = marker.bounds.height > 0
                guard isDocked != next else { return }
                isDocked = next
                // Do not mutate SwiftUI state during UIKit's layout pass.
                DispatchQueue.main.async { [weak self] in self?.onDockedChange?(next) }
            }
        }
    }
#endif
