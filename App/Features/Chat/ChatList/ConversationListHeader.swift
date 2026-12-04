import SwiftUI

struct ConversationListHeader<Leading: View, Actions: View>: View {
    @Environment(\.conversationWindowMode) private var windowMode

    #if os(macOS)
        private let inset: CGFloat = 10
        private let spacing: CGFloat = 6
    #else
        private let inset: CGFloat = 16
        private let spacing: CGFloat = 8
    #endif

    @Binding var selection: ConversationListScope
    var badges = ConversationTabBadges()
    var badgeColor = ConversationListPreferences.defaultUnreadBadgeColor
    var archivedBadges: ConversationTabBadges? = nil
    var archiveProgress: CGFloat = 0
    var isArchived = false
    var showsTabs = true
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: 0) {
            if windowMode == .windowed {
                titleBand
            } else if showsTabs && isArchived {
                archiveTitle
                    .padding(.bottom, 6)
            }
            if showsTabs { tabs }
        }
        #if os(macOS)
            .padding(.top, windowMode == .fullScreen ? 8 : 0)
        #endif
        .background {
            Rectangle().fill(.regularMaterial)
                #if os(iOS)
                    .ignoresSafeArea(.container, edges: .top)
                #endif
                .allowsHitTesting(false)
        }
    }

    private var titleBand: some View {
        #if os(macOS)
            MacConversationListHeader(content: titleBandContent)
        #else
            // iPadOS draws the native window controls over the leading side.
            HStack(spacing: 8, content: titleBandContent)
                .padding(.leading, 96)
                .padding(.trailing, inset)
                .frame(height: CircularHeaderIcon.diameter)
                .padding(.bottom, 8)
        #endif
    }

    @ViewBuilder
    private func titleBandContent() -> some View {
        if showsTabs && isArchived { archiveTitle }
        Spacer(minLength: 0)
        if showsTabs { actions() }
    }

    private var archiveTitle: some View {
        Text("Archived")
            .font(.headline)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }

    private var tabs: some View {
        HStack(spacing: spacing) {
            leading()
                .frame(width: CircularHeaderIcon.diameter, height: CircularHeaderIcon.diameter)
            ConversationScopePicker(
                selection: $selection, badges: badges, badgeColor: badgeColor,
                archivedBadges: archivedBadges, archiveProgress: archiveProgress)
            if windowMode != .windowed { actions() }
        }
        .padding(.horizontal, inset)
        .padding(.bottom, 8)
    }
}

#if os(iOS)
    extension EnvironmentValues {
        @Entry var conversationListHeaderClearance: CGFloat? = nil
    }

    /// Reserve space in scroll content, not in the viewport. Both the rows and
    /// the material can then extend behind the status bar without moving the controls.
    struct ConversationListHeaderOverlay<Header: View>: ViewModifier {
        let isSearching: Bool
        @ViewBuilder let header: () -> Header
        @State private var height: CGFloat = 0

        func body(content: Content) -> some View {
            GeometryReader { geometry in
                content
                    .environment(
                        \.conversationListHeaderClearance,
                        isSearching ? nil : height + geometry.safeAreaInsets.top
                    )
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if isSearching { header() }
                    }
                    .overlay(alignment: .top) {
                        if !isSearching {
                            header()
                                .onGeometryChange(for: CGFloat.self) {
                                    $0.size.height
                                } action: {
                                    height = $0
                                }
                        }
                    }
            }
        }
    }
#endif

struct ConversationListSearchButton: View {
    let action: () -> Void

    var body: some View {
        CircularHeaderButton(systemImage: "plus.magnifyingglass", action: action)
            .accessibilityLabel("Search conversations")
            .accessibilityIdentifier("conversation-list-search")
            .help("Search conversations")
    }
}
