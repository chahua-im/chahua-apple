#if os(macOS)
    import SwiftUI

    struct MacConversationListHeader<Content: View>: View {
        @ViewBuilder let content: () -> Content
        @FocusState private var isHeaderFocused: Bool

        var body: some View {
            // Content extends behind the transparent title bar; ordinary padding
            // reserves the native traffic lights without changing window dragging.
            HStack(spacing: 8, content: content)
                .buttonStyle(.plain)
                .padding(.leading, 100)
                .padding(.trailing, 16)
                .frame(height: MacConversationWindowChrome.titleBandHeight)
                .padding(.bottom, 2)
                // Keep automatic window-entry focus off Search. Explicit search
                // clicks/shortcuts and the conversation editor retain their own focus.
                .focusable()
                .focusEffectDisabled()
                .focused($isHeaderFocused)
                .defaultFocus($isHeaderFocused, true)
        }
    }

#endif
