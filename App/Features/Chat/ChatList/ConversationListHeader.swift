import SwiftUI

struct ConversationListHeader<Leading: View, Actions: View>: View {
    #if os(iOS)
        @Environment(\.conversationListHasScrolledBehindHeader) private var hasScrolledBehindHeader
    #endif

    @Binding var selection: ConversationListScope
    var badges = ConversationTabBadges()
    var badgeColor = ConversationListPreferences.defaultUnreadBadgeColor
    var archivedBadges: ConversationTabBadges? = nil
    var archiveProgress: CGFloat = 0
    var isArchived = false
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ConversationListHeaderLayout(isArchived: isArchived) {
            leading()
                .frame(width: CircularHeaderIcon.diameter, height: CircularHeaderIcon.diameter)
            ConversationScopePicker(
                selection: $selection, badges: badges, badgeColor: badgeColor,
                archivedBadges: archivedBadges, archiveProgress: archiveProgress)
        } actions: {
            actions()
        }
        .background {
            #if os(iOS)
                if hasScrolledBehindHeader {
                    Rectangle().fill(.regularMaterial)
                        .ignoresSafeArea(.container, edges: .top)
                        .allowsHitTesting(false)
                }
            #else
                Rectangle().fill(.regularMaterial)
                    .allowsHitTesting(false)
            #endif
        }
    }
}

/// List and search controls occupy the same slots when the sidebar switches modes.
struct ConversationListHeaderLayout<Controls: View, Actions: View>: View {
    @Environment(\.conversationWindowMode) private var windowMode
    var isArchived = false
    var showsArchiveTitle = true
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let actions: () -> Actions

    #if os(macOS)
        private let inset: CGFloat = 10
        private let spacing: CGFloat = 6
    #else
        private let inset: CGFloat = 16
        private let spacing: CGFloat = 8
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if windowMode == .windowed {
                titleBand
            } else if isArchived {
                archiveTitle.padding(.bottom, 6)
            }
            HStack(spacing: spacing) {
                controls()
                if windowMode != .windowed { actions() }
            }
            .padding(.horizontal, inset)
            .padding(.bottom, 8)
        }
        #if os(macOS)
            .padding(.top, windowMode == .fullScreen ? 8 : 0)
        #endif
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
        if isArchived { archiveTitle }
        Spacer(minLength: 0)
        actions()
    }

    private var archiveTitle: some View {
        Text("Archived")
            .font(.headline)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
            .opacity(showsArchiveTitle ? 1 : 0)
            .accessibilityHidden(!showsArchiveTitle)
    }
}

#if os(iOS)
    extension EnvironmentValues {
        @Entry var conversationListHeaderClearance: CGFloat? = nil
        @Entry var conversationListHasScrolledBehindHeader = false
    }

    struct ConversationListScrolledBehindHeaderKey: PreferenceKey {
        static let defaultValue = false

        static func reduce(value: inout Bool, nextValue: () -> Bool) {
            value = value || nextValue()
        }
    }

    struct ConversationListRefreshSpinnerKey: PreferenceKey {
        static let defaultValue = false

        static func reduce(value: inout Bool, nextValue: () -> Bool) {
            value = value || nextValue()
        }
    }

    struct ConversationListRefreshSpinner: View {
        static let height: CGFloat = 36

        var body: some View {
            ProgressView().frame(maxWidth: .infinity).frame(height: Self.height)
                .allowsHitTesting(false)
        }
    }

    /// Reserve space in scroll content, not in the viewport. Both the rows and
    /// the material can then extend behind the status bar without moving the controls.
    struct ConversationListHeaderOverlay<Header: View>: ViewModifier {
        let isSearching: Bool
        @ViewBuilder let header: () -> Header
        @State private var height: CGFloat = 0
        @State private var hasScrolledBehindHeader = false
        @State private var showsRefreshSpinner = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        func body(content: Content) -> some View {
            GeometryReader { geometry in
                content
                    .environment(
                        \.conversationListHeaderClearance,
                        isSearching ? nil : height + geometry.safeAreaInsets.top
                    )
                    .onPreferenceChange(ConversationListScrolledBehindHeaderKey.self) {
                        hasScrolledBehindHeader = $0
                    }
                    .onPreferenceChange(ConversationListRefreshSpinnerKey.self) {
                        showsRefreshSpinner = $0
                    }
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if isSearching { header() }
                    }
                    .overlay(alignment: .top) {
                        if !isSearching {
                            header()
                                .environment(
                                    \.conversationListHasScrolledBehindHeader,
                                    hasScrolledBehindHeader
                                )
                                .onGeometryChange(for: CGFloat.self) {
                                    $0.size.height
                                } action: {
                                    height = $0
                                }
                                .overlay(alignment: .bottom) {
                                    if showsRefreshSpinner {
                                        ConversationListRefreshSpinner()
                                            .offset(y: ConversationListRefreshSpinner.height)
                                            .transition(.opacity)
                                    }
                                }
                                .animation(
                                    reduceMotion ? nil : .easeInOut(duration: 0.2),
                                    value: showsRefreshSpinner)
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
