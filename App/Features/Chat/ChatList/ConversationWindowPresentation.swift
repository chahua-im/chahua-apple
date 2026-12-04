import SwiftUI

enum ConversationWindowMode: Equatable {
    case phone, fullScreen, windowed

    nonisolated static var platformDefault: Self {
        #if os(macOS)
            .windowed
        #else
            .phone
        #endif
    }
}

extension EnvironmentValues {
    @Entry var conversationWindowMode = ConversationWindowMode.platformDefault
}

/// Install once per scene, above both the split and compact navigation trees.
struct ConversationWindowPresentation: ViewModifier {
    @State private var mode = ConversationWindowMode.platformDefault

    func body(content: Content) -> some View {
        content
            .environment(\.conversationWindowMode, mode)
            .background {
                NativeConversationWindowObserver { mode = $0 }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}
