#if os(macOS)
    import SwiftUI

    /// One progress value drives both moving lists and the header's badge and control cross-fades.
    /// Keeping both list trees mounted also retains each scope's native scroll position.
    struct MacArchiveSidebar<
        Account: View, Actions: View, Content: View, SearchField: View, Search: View
    >: View {
        let isArchived: Bool
        var allowsInteractiveBack = true
        let isSearching: Bool
        let activeBadges: ConversationTabBadges
        let archivedBadges: ConversationTabBadges
        let badgeColor: ConversationUnreadBadgeColor
        @Binding var selection: ConversationListScope
        @ViewBuilder let searchField: () -> SearchField
        let onBack: () -> Void
        @ViewBuilder let account: () -> Account
        @ViewBuilder let actions: () -> Actions
        @ViewBuilder let list: (Bool) -> Content
        @ViewBuilder let search: () -> Search
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var progress: CGFloat

        init(
            isArchived: Bool, allowsInteractiveBack: Bool = true, isSearching: Bool = false,
            activeBadges: ConversationTabBadges, archivedBadges: ConversationTabBadges,
            badgeColor: ConversationUnreadBadgeColor,
            selection: Binding<ConversationListScope>,
            onBack: @escaping () -> Void,
            @ViewBuilder searchField: @escaping () -> SearchField,
            @ViewBuilder account: @escaping () -> Account,
            @ViewBuilder actions: @escaping () -> Actions,
            @ViewBuilder list: @escaping (Bool) -> Content,
            @ViewBuilder search: @escaping () -> Search
        ) {
            self.isArchived = isArchived
            self.allowsInteractiveBack = allowsInteractiveBack
            self.isSearching = isSearching
            self.activeBadges = activeBadges
            self.archivedBadges = archivedBadges
            self.badgeColor = badgeColor
            _selection = selection
            self.searchField = searchField
            self.onBack = onBack
            self.account = account
            self.actions = actions
            self.list = list
            self.search = search
            _progress = State(initialValue: isArchived ? 1 : 0)
        }

        private var animation: Animation {
            .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.32)
        }

        var body: some View {
            GeometryReader { geometry in
                let header = ConversationListHeader(
                    selection: $selection, badges: activeBadges, badgeColor: badgeColor,
                    archivedBadges: archivedBadges, archiveProgress: progress,
                    isArchived: isArchived, showsTabs: !isSearching
                ) {
                    ZStack {
                        account()
                            .opacity(1 - progress)
                            .allowsHitTesting(!isArchived)
                            .accessibilityHidden(isArchived)
                        CircularHeaderButton(systemImage: "chevron.backward", action: onBack)
                            .opacity(progress)
                            .allowsHitTesting(isArchived)
                            .accessibilityHidden(!isArchived)
                            .accessibilityLabel("Back to chats")
                            .accessibilityIdentifier("archived-back")
                    }
                } actions: {
                    actions()
                }

                ZStack(alignment: .top) {
                    layers(width: geometry.size.width) {
                        list(false)
                    } archived: {
                        list(true)
                    }
                    .opacity(isSearching ? 0 : 1)
                    .allowsHitTesting(!isSearching)
                    .accessibilityHidden(isSearching)
                    if isSearching {
                        VStack(spacing: 0) {
                            searchField()
                                .padding(.horizontal, 14)
                                .padding(.bottom, 8)
                            search()
                        }
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) { header }
                .background {
                    MacSidebarBackGesture(
                        isEnabled: isArchived && allowsInteractiveBack && !isSearching,
                        onChange: { distance in
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                progress = 1 - min(1, max(0, distance / geometry.size.width))
                            }
                        },
                        onFinish: { committed in
                            withAnimation(animation) { progress = isArchived ? 1 : 0 }
                            if committed { onBack() }
                        })
                }
            }
            .onChange(of: isArchived) { _, archived in
                withAnimation(animation) { progress = archived ? 1 : 0 }
            }
            .onExitCommand {
                if isArchived && allowsInteractiveBack && !isSearching { onBack() }
            }
            .background {
                Button("Back to chats") { onBack() }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(!isArchived || !allowsInteractiveBack || isSearching)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }

        private func layers<Active: View, Archived: View>(
            width: CGFloat, @ViewBuilder active: () -> Active,
            @ViewBuilder archived: () -> Archived
        ) -> some View {
            ZStack(alignment: .topLeading) {
                active()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .offset(x: reduceMotion ? 0 : -0.3 * width * progress)
                    .opacity(1 - progress)
                    .allowsHitTesting(!isArchived)
                    .accessibilityHidden(isArchived)
                archived()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .offset(x: reduceMotion ? 0 : width * (1 - progress))
                    .opacity(progress)
                    .allowsHitTesting(isArchived)
                    .accessibilityHidden(!isArchived)
            }
            .clipped()
        }
    }

    struct MacSidebarSearchField: View {
        @Binding var query: String
        let focusRequest: Int
        let onClose: () -> Void
        let onSubmit: () -> Void
        let onMoveSelection: (Int) -> Void
        @FocusState private var isFocused: Bool

        var body: some View {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                TextField("Search (⌘K)", text: $query)
                    .font(.system(size: 13))
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($isFocused)
                    .accessibilityLabel("Search conversations")
                    .accessibilityIdentifier("sidebar-search")
                    .onSubmit(onSubmit)
                    .onKeyPress(.upArrow) {
                        onMoveSelection(-1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        onMoveSelection(1)
                        return .handled
                    }
                Button(action: cancelSearch) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel("Close search")
                .accessibilityIdentifier("sidebar-search-cancel")
                .help("Close search")
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isFocused ? Color.accentColor : .clear, lineWidth: 1.5)
            }
            .onAppear { isFocused = true }
            .onChange(of: focusRequest) { _, _ in isFocused = true }
            .onExitCommand(perform: cancelSearch)
        }

        private func cancelSearch() {
            isFocused = false
            onClose()
        }
    }
#endif
