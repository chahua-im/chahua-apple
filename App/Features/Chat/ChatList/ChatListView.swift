import ChahuaAPI
import Combine
import SwiftUI

#if os(iOS)
    private struct ConversationListBottomSafeAreaKey: EnvironmentKey {
        static let defaultValue: CGFloat? = nil
    }

    extension EnvironmentValues {
        /// NavigationStack resets inherited insets; preserve shell playback clearance.
        var conversationListBottomSafeArea: CGFloat? {
            get { self[ConversationListBottomSafeAreaKey.self] }
            set { self[ConversationListBottomSafeAreaKey.self] = newValue }
        }
    }
#endif

struct ChatListView: View {
    @Environment(\.isWideChatLayout) private var isWideChatLayout
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @AppStorage(AppLanguage.storageKey) private var languageRawValue = AppLanguage.system.rawValue
    @ObservedObject var store: ChatStore
    @ObservedObject var drafts: ChatDraftStore
    let currentUserID: Int32
    @Binding var scope: ConversationListScope
    var archivedMode = false
    var showThreadsInMessages = ConversationListPreferences.defaultShowThreadsInMessages
    var onOpenArchived: (() -> Void)?
    var onOpenFriendRequestHistory: (() -> Void)?
    var onOpenFriendRequest: ((FriendRequestProfileContext) -> Void)?
    var badgeColor = ConversationListPreferences.defaultUnreadBadgeColor
    var presentation: ConversationListPresentation? = nil
    var isActive = true
    var showsListStatus = true
    var refreshesOnResume = false
    var onSearch: (() -> Void)? = nil
    let selectedConversationID: ConversationKey?
    let onSelectConversation: (ConversationListItem) -> Void
    @State private var refresh: ConversationListRefresh?
    @State private var hasEnteredBackground = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var archiveEntrySnapshotCache = ConversationListSnapshotCache()
    @State private var revealedConversationID: ConversationKey?
    @State private var conversationStateConsumer = UUID()
    @State private var listSnapshotCache = ConversationListSnapshotCache()
    @State private var swipeActionCache = ConversationListSwipeActionCache()
    @State private var notificationChat: ChatListItem?
    @State private var archiveConfirmation: ArchiveConfirmation?
    @StateObject private var scrollScope = ConversationListScrollScope()
    @State private var isListVisible = false
    #if os(iOS)
        @Environment(\.conversationListBottomSafeArea) private var bottomSafeArea
    #endif
    #if os(macOS)
        @StateObject private var overlayScrollers = ChatListOverlayScrollerScope()
    #endif

    private struct LoadID: Equatable {
        let scope: ConversationListScope
        let archived: Bool
        let showThreadsInMessages: Bool
    }

    private struct ActivityID: Equatable {
        let list: LoadID
        let active: Bool
        let canFetchHistory: Bool
        let currentUserID: Int32
    }

    private struct SavedPageRequest: Equatable {
        let activity: ActivityID
        let chatCursor: CachedListPage.Cursor?
        let threadCursor: CachedListPage.Cursor?
    }

    @State private var showsGroupRequests = false

    private struct ConsumerID: Equatable {
        let conversations: [ConversationRef]
        let active: Bool
    }

    private struct ArchiveConfirmationContext: Equatable {
        let currentUserID: Int32
        let profileUserID: Int32?
        let storeID: ObjectIdentifier
        let list: LoadID
        let selectedConversationID: ConversationKey?
    }

    private struct ArchiveConfirmation {
        let conversation: ConversationKey
        let action: ConversationListAction
        let context: ArchiveConfirmationContext
    }

    private var archiveConfirmationContext: ArchiveConfirmationContext {
        .init(
            currentUserID: currentUserID, profileUserID: store.currentUserProfile?.uid,
            storeID: ObjectIdentifier(store),
            list: LoadID(
                scope: scope, archived: archivedMode, showThreadsInMessages: showThreadsInMessages),
            selectedConversationID: selectedConversationID)
    }

    private enum ListAlert {
        case archive(ArchiveConfirmation)
        case failure(String)
    }

    private var listAlert: ListAlert? {
        guard isActive else { return nil }
        if let archiveConfirmation { return .archive(archiveConfirmation) }
        return store.listActionError.map(ListAlert.failure)
    }

    private var listAlertTitle: LocalizedStringKey {
        if case .archive(let confirmation) = listAlert {
            return confirmation.action == .unarchive
                ? "Unarchive conversation?" : "Archive conversation?"
        }
        return "Conversation actions"
    }

    private func dismissListAlert() {
        if archiveConfirmation != nil {
            archiveConfirmation = nil
        } else {
            store.listActionError = nil
        }
    }

    private var chatPhase: ChatListLoadPhase {
        archivedMode ? store.state.archivedChatListLoadPhase : store.state.chatListLoadPhase
    }

    private var threadPhase: ChatListLoadPhase {
        archivedMode ? store.state.archivedThreadListLoadPhase : store.state.threadListLoadPhase
    }

    private var includesThreads: Bool {
        scope.includesThreads(showThreadsInMessages: showThreadsInMessages)
    }

    private var includesFriendRequests: Bool {
        !archivedMode && (scope == .messages || scope == .dms)
    }

    private var hasArchivedConversations: Bool {
        (scope.includesChats
            && store.state.archivedChats.contains {
                scope == .messages || (scope == .groups && $0.kind == .group)
                    || (scope == .dms && $0.kind == .dm)
            }) || (includesThreads && !store.state.archivedThreads.isEmpty)
            || (scope.includesChats && store.state.archivedChatListLoadPhase == .failed)
            || (includesThreads && store.state.archivedThreadListLoadPhase == .failed)
            || (scope.includesChats && store.state.savedListHasMore.contains(.archivedChats))
            || (includesThreads && store.state.savedListHasMore.contains(.archivedThreads))
    }

    private var hasMoreSavedConversations: Bool {
        (scope.includesChats
            && store.state.savedListHasMore.contains(archivedMode ? .archivedChats : .activeChats))
            || (includesThreads
                && store.state.savedListHasMore.contains(
                    archivedMode ? .archivedThreads : .activeThreads))
    }
    private var savedPageRequest: SavedPageRequest {
        SavedPageRequest(
            activity: activityID,
            chatCursor: scope.includesChats
                ? store.state.savedListCursors[archivedMode ? .archivedChats : .activeChats] : nil,
            threadCursor: includesThreads
                ? store.state.savedListCursors[archivedMode ? .archivedThreads : .activeThreads]
                : nil)
    }

    private var savedPagingFailed: Bool {
        (scope.includesChats
            && store.state.savedListPagePhases[archivedMode ? .archivedChats : .activeChats]
                == .failed)
            || (includesThreads
                && store.state.savedListPagePhases[archivedMode ? .archivedThreads : .activeThreads]
                    == .failed)
    }

    private func loadMoreSavedConversations(retry: Bool = false) async {
        guard isActive else { return }
        await store.loadMoreSavedConversations(
            chats: scope.includesChats, threads: includesThreads,
            archived: archivedMode, retry: retry)
    }

    var body: some View {
        listViewport.task(id: activityID) {
            if isActive { await loadScope() }
        }
    }

    private var activityID: ActivityID {
        ActivityID(
            list: LoadID(
                scope: scope, archived: archivedMode, showThreadsInMessages: showThreadsInMessages),
            active: isActive, canFetchHistory: store.canFetchHistory, currentUserID: currentUserID)
    }

    #if os(iOS)
        @Environment(\.conversationListHeaderClearance) private var headerClearance
    #endif

    @ViewBuilder
    private var listViewport: some View {
        #if os(iOS)
            GeometryReader { geometry in
                conversationList(bottomInset: bottomSafeArea ?? geometry.safeAreaInsets.bottom)
                    .ignoresSafeArea(.container, edges: headerClearance == nil ? [] : .top)
            }
        #else
            conversationList(bottomInset: 0)
        #endif
    }

    private func conversationList(bottomInset: CGFloat) -> some View {
        let snapshot = listSnapshotCache.snapshot(
            chats: archivedMode ? store.state.archivedChats : store.state.chats,
            threads: archivedMode ? store.state.archivedThreads : store.state.threads,
            scope: scope, archived: archivedMode, showThreadsInMessages: showThreadsInMessages,
            draftUpdatedAt: drafts.draftUpdatedAt, pendingPreviews: store.pendingListPreviews)
        let items = snapshot.items
        let language = AppLanguage(rawValue: languageRawValue) ?? .system
        let swipeActions = swipeActionCache.actions(language: language, locale: locale)
        let loadStatus = ConversationListLoadStatus(
            state: store.state, scope: scope, archivedMode: archivedMode,
            showThreadsInMessages: showThreadsInMessages,
            refresh: refresh, canFetchHistory: store.canFetchHistory,
            isActive: isActive && showsListStatus)
        let viewport = ConversationListViewport {
            if loadStatus.showsRetry {
                retryRow
                    #if os(iOS)
                        .background(ConversationListScrollMarker(scope: scrollScope))
                    #endif
            }
            if includesFriendRequests {
                FriendRequestInboxView(
                    inbox: store.friendRequestInbox, currentUserID: currentUserID,
                    canFetchHistory: store.canFetchHistory, content: .status
                )
                #if os(iOS)
                    .background(ConversationListScrollMarker(scope: scrollScope))
                #endif
            }
            if !archivedMode, scope == .messages {
                GroupInviteInboxEntry(inbox: store.joinRequestInbox) { showsGroupRequests = true }
                    #if os(iOS)
                        .background(ConversationListScrollMarker(scope: scrollScope))
                        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    #else
                        .padding(.horizontal, usesDesktopDensity ? 8 : 0)
                        .padding(.bottom, usesDesktopDensity ? 2 : 0)
                    #endif
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            if !archivedMode, let onOpenArchived, hasArchivedConversations {
                Button(action: onOpenArchived) { archivedEntry }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("archived-conversations")
                    #if os(iOS)
                        .background(ConversationListScrollMarker(scope: scrollScope))
                    #endif
                    #if os(macOS)
                        .padding(.horizontal, usesDesktopDensity ? 8 : 0)
                        .padding(.bottom, usesDesktopDensity ? 2 : 0)
                    #else
                        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    #endif
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            // Match the PWA Friends list: records remain visible even with no pending requests.
            if !archivedMode, scope == .dms, let onOpenFriendRequestHistory {
                Button(action: onOpenFriendRequestHistory) { friendRequestHistoryEntry }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("friend-request-records")
                    #if os(iOS)
                        .background(ConversationListScrollMarker(scope: scrollScope))
                    #endif
                    #if os(macOS)
                        .padding(.horizontal, usesDesktopDensity ? 8 : 0)
                        .padding(.bottom, usesDesktopDensity ? 2 : 0)
                    #else
                        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    #endif
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            if includesFriendRequests {
                FriendRequestInboxView(
                    inbox: store.friendRequestInbox, currentUserID: currentUserID,
                    canFetchHistory: store.canFetchHistory, content: .requests,
                    onOpenRequest: onOpenFriendRequest
                )
                #if os(iOS)
                    .background(ConversationListScrollMarker(scope: scrollScope))
                #endif
            }
            if items.isEmpty && !hasMoreSavedConversations && isLoaded {
                ChahuaEmptyStateView(
                    title: archivedMode ? "No archived conversations" : "No conversations",
                    message: archivedMode
                        ? "Archived conversations in this category will appear here."
                        : "Conversations in this category will appear here.",
                    systemImage: scope == .threads ? "text.bubble" : "bubble.left.and.bubble.right"
                )
                #if os(iOS)
                    .background(ConversationListScrollMarker(scope: scrollScope))
                #endif
            }
            if items.isEmpty && !hasMoreSavedConversations && !isLoaded && !store.canFetchHistory {
                Text("No conversations downloaded")
                    .foregroundStyle(ChahuaTheme.secondaryText)
                    .font(.caption)
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
            }
            #if os(iOS)
                // Without a row the native List has no descendant marker to
                // configure the refresh control during the first load.
                if items.isEmpty && !hasMoreSavedConversations && !isLoaded
                    && !loadStatus.showsRetry
                {
                    ConversationListScrollMarker(scope: scrollScope)
                        .frame(height: 1)
                        .environment(\.defaultMinListRowHeight, 0)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .accessibilityHidden(true)
                }
            #endif
            ForEach(items) { item in
                ConversationListSwipeRow(
                    row: ConversationListRow(
                        item: item,
                        draft: drafts.draftText(chatID: item.id.chatID, threadID: item.id.threadID),
                        pending: store.pendingListPreviews[item.id],
                        store: store, currentUserID: currentUserID,
                        isSelected: selectedConversationID == item.id, badgeColor: badgeColor,
                        localization: swipeActions),
                    selectionColor: selectionColor, archived: archivedMode,
                    pendingAction: store.pendingListAction(for: item.id),
                    actions: swipeActions, revealedID: $revealedConversationID,
                    onSelect: { onSelectConversation(item) },
                    onAction: { performSwipeAction($0, on: item) }
                )
                #if os(iOS)
                    .background(ConversationListScrollMarker(scope: scrollScope))
                    .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                #else
                    .padding(.horizontal, usesDesktopDensity ? 8 : 0)
                    .padding(.bottom, usesDesktopDensity ? 2 : 0)
                #endif
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            #if os(iOS)
                .listSectionSeparator(.hidden, edges: .top)
            #endif
            if hasMoreSavedConversations {
                VStack(spacing: 8) {
                    if savedPagingFailed {
                        Text("Could not load more conversations")
                            .foregroundStyle(.secondary)
                        Button("Retry") {
                            Task { await loadMoreSavedConversations(retry: true) }
                        }
                    } else {
                        Color.clear.frame(height: 1).accessibilityHidden(true)
                    }
                }
                .padding(.vertical, savedPagingFailed ? 12 : 0)
                .task(id: savedPageRequest) { await loadMoreSavedConversations() }
                #if os(iOS)
                    .environment(\.defaultMinListRowHeight, 0)
                    .listRowInsets(EdgeInsets())
                    .background(ConversationListScrollMarker(scope: scrollScope))
                #endif
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
            }
        }
        #if os(macOS)
            // Preserve sidebar spacing without List's per-cell hosting/sizing.
            .contentMargins(.top, usesDesktopDensity ? 2 : 0, for: .scrollContent)
            .contentMargins(.bottom, 0, for: .scrollContent)
        #else
            .contentMargins(.bottom, 0, for: .scrollContent)
            .contentMargins(.top, headerClearance ?? 0, for: .scrollIndicators)
        #endif
        .contentMargins(.horizontal, 0, for: .scrollContent)
        .safeAreaPadding(.bottom, bottomInset)
        #if os(iOS)
            .scrollContentBackground(.hidden)
        #endif
        #if os(macOS)
            .background(
                ConversationListViewportMarker(
                    scrollScope: scrollScope, scrollerScope: overlayScrollers))
        #else
            .background(ConversationListScrollMarker(scope: scrollScope, keepsScopeAlive: true))
            .refreshable { await performManualRefresh(.nativePull) }
            .preference(
                key: ConversationListScrolledBehindHeaderKey.self,
                value: headerClearance != nil && isActive && scrollScope.hasScrolledBehindHeader
            )
        #endif
        .modifier(
            ConversationListProgress(
                status: loadStatus, inbox: store.friendRequestInbox, scrollScope: scrollScope)
        )
        .clipped()
        #if os(iOS)
            // Keep the viewport edge-to-edge, but reserve the original safe area
            // (including playback chrome) inside the scrollable content.
            .ignoresSafeArea(.container, edges: .bottom)
        #endif
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { hasEnteredBackground = true }
            guard phase == .active, hasEnteredBackground else { return }
            hasEnteredBackground = false
            guard refreshesOnResume, isListVisible, store.canFetchHistory else { return }
            Task { await performManualRefresh() }
        }
        .accessibilityActions {
            Button("Search conversations") { revealSearch() }
            Button("Refresh conversations") { Task { await performManualRefresh() } }
        }
        .background {
            HStack(spacing: 0) {
                #if os(iOS)
                    Button("Search conversations") { revealSearch() }
                        .keyboardShortcut("k", modifiers: .command)
                #endif
                Button("Refresh conversations") { Task { await performManualRefresh() } }
                    .keyboardShortcut("r", modifiers: .command)
            }
            .disabled(!isListVisible || !isActive)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        return configure(viewport, conversations: snapshot.conversationRefs)
    }

    private func configure(_ viewport: some View, conversations: [ConversationRef]) -> some View {
        viewport
            .onAppear { configureListPresentation() }
            .onReceive(
                presentation?.requests.eraseToAnyPublisher()
                    ?? Empty<ConversationListPresentation.Request, Never>().eraseToAnyPublisher()
            ) { _ in
                scrollScope.reset()
            }
            .onChange(of: scope) { _, _ in resetScopePresentation() }
            .onChange(of: archivedMode) { _, _ in resetScopePresentation() }
            .onChange(of: currentUserID) { _, _ in resetScopePresentation() }
            .onChange(of: selectedConversationID) { _, _ in revealedConversationID = nil }
            .onChange(of: isActive) { _, active in
                if !active {
                    revealedConversationID = nil
                    archiveConfirmation = nil
                    notificationChat = nil
                }
            }
            .onChange(of: archiveConfirmationContext) { _, _ in archiveConfirmation = nil }
            .onDisappear {
                isListVisible = false
                revealedConversationID = nil
                archiveConfirmation = nil
                scrollScope.onRefresh = nil
                scrollScope.detach()
                store.removeConversationStateScope(for: conversationStateConsumer)
            }
            .task(
                id: ConsumerID(
                    conversations: conversations,
                    active: isActive && store.canFetchHistory)
            ) {
                if isActive && store.canFetchHistory {
                    store.setConversationStateScope(
                        conversations, for: conversationStateConsumer)
                } else {
                    store.removeConversationStateScope(for: conversationStateConsumer)
                }
            }
            .sheet(isPresented: $showsGroupRequests) {
                GroupInviteInboxView(store: store, inbox: store.joinRequestInbox)
            }
            .sheet(item: $notificationChat) { chat in
                NavigationStack {
                    ChatNotificationSettingsView(store: store, chat: chat)
                }
                .frame(minWidth: 320, minHeight: 420)
            }
            .alert(
                listAlertTitle,
                isPresented: Binding(
                    get: { listAlert != nil },
                    set: { if !$0 { dismissListAlert() } }),
                presenting: listAlert
            ) { alert in
                switch alert {
                case .archive(let confirmation):
                    if confirmation.action == .archive {
                        Button("Archive") { confirmArchiveAction(confirmation) }
                    } else {
                        Button("Unarchive") { confirmArchiveAction(confirmation) }
                    }
                    Button("Cancel", role: .cancel) { archiveConfirmation = nil }
                case .failure:
                    Button("OK") { store.listActionError = nil }
                }
            } message: { alert in
                if case .failure(let message) = alert { Text(message) }
            }
    }

    private var usesDesktopDensity: Bool {
        ConversationListMetrics.usesDesktopDensity(isWide: isWideChatLayout)
    }

    private func revealSearch() {
        onSearch?()
    }

    private func configureListPresentation() {
        isListVisible = true
        scrollScope.activate()
        scrollScope.presentation = presentation
        scrollScope.select(scope: scope, archived: archivedMode, currentUserID: currentUserID)
        scrollScope.onRefresh = { Task { await performManualRefresh() } }
    }

    private func resetScopePresentation() {
        revealedConversationID = nil
        scrollScope.select(
            scope: scope, archived: archivedMode, currentUserID: currentUserID)
        scrollScope.onRefresh = { Task { await performManualRefresh() } }
    }

    @ViewBuilder
    private var retryRow: some View {
        if !store.canFetchHistory {
            HStack {
                Label("Offline", systemImage: "network.slash")
                    .foregroundStyle(ChahuaTheme.secondaryText)
                Spacer()
                Button("Retry") { Task { await retryConversations() } }
            }
            .font(.caption)
            .listRowSeparator(.hidden)
        } else {
            Button {
                Task { await retryConversations() }
            } label: {
                Label("Couldn't load conversations. Retry", systemImage: "arrow.clockwise")
            }
            .listRowSeparator(.hidden)
        }
    }

    private func retryConversations() async {
        await store.retryConversations(
            chats: scope.includesChats, threads: includesThreads, archived: archivedMode)
        await refreshFriendRequestsIfNeeded()
    }

    private func performManualRefresh(_ source: ConversationListRefresh = .manual) async {
        guard isActive, refresh == nil else { return }
        refresh = source
        scrollScope.isRefreshing = true
        defer {
            refresh = nil
            scrollScope.isRefreshing = false
        }
        await store.refreshConversations(
            chats: scope.includesChats,
            threads: scope.includesThreads(showThreadsInMessages: showThreadsInMessages),
            archived: archivedMode)
        await refreshFriendRequestsIfNeeded()
    }

    private var archivedEntry: some View {
        let badges = ConversationTabBadges(
            summaries: store.state.conversationUnreadSummaries,
            archived: true, showThreadsInMessages: showThreadsInMessages)
        return ConversationListRowContent(isWide: isWideChatLayout) { diameter in
            AvatarFrame(diameter: diameter) { _ in
                (usesDesktopDensity
                    ? Color(red: 142 / 255, green: 142 / 255, blue: 147 / 255)
                    : ChahuaTheme.ChatList.primary)
                    .overlay {
                        Image(systemName: "archivebox")
                            .font(usesDesktopDensity ? .system(size: 20) : .title2)
                            .foregroundStyle(.white)
                    }
            }
            .accessibilityHidden(true)
        } title: {
            Text("Archived")
        } titleAccessory: {
            // This shortcut represents a folder, not the activity of one conversation.
            EmptyView()
        } subtitle: {
            #if os(macOS)
                Text(archivedEntrySubtitle)
            #else
                Text("View archived chats and threads")
            #endif
        } subtitleAccessories: {
            if let label = badges.archiveEntryLabel(for: scope) {
                ConversationListActivityBadge(isSingleCharacter: label.count == 1) {
                    Text(label).monospacedDigit()
                }
                .accessibilityLabel(badges.archiveEntryAccessibilityValue(for: scope))
            }
        }
        .contentShape(Rectangle())
    }

    private var archivedEntrySubtitle: String {
        let snapshot = archiveEntrySnapshotCache.snapshot(
            chats: store.state.archivedChats, threads: store.state.archivedThreads,
            scope: scope, archived: true, showThreadsInMessages: showThreadsInMessages,
            draftUpdatedAt: drafts.draftUpdatedAt, pendingPreviews: store.pendingListPreviews)
        let names = snapshot.items.prefix(3).map(\.title).joined(separator: ", ")
        return names.isEmpty
            ? AppLanguage.localized("View archived chats and threads")
            : names
                + (snapshot.items.count > 3 ? "…" : "")
    }

    private var friendRequestHistoryEntry: some View {
        HStack(
            spacing: usesDesktopDensity ? 10 : (isWideChatLayout ? 8 : ChahuaTheme.Spacing.medium)
        ) {
            AvatarFrame(
                diameter: ConversationListMetrics.avatarDiameter(isWide: isWideChatLayout)
            ) { _ in
                ChahuaTheme.ChatList.primary
                    .overlay {
                        Image(systemName: "person.crop.circle.badge.clock")
                            .font(.title2)
                            .foregroundStyle(.white)
                    }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: usesDesktopDensity ? 3 : 4) {
                Text("Friend Requests")
                    .font(usesDesktopDensity ? .system(size: 14, weight: .semibold) : .headline)
                Text("View friend request records")
                    .modifier(ConversationListSubtitleStyle(isSelected: false))
            }
            Spacer(minLength: 8)
        }
        .modifier(ConversationListRowLayout())
        .contentShape(Rectangle())
    }

    private var selectionColor: Color {
        guard usesDesktopDensity else { return ChahuaTheme.ChatList.primary }
        // Reference blue in light mode; a lighter blue retains contrast on dark glass.
        return colorScheme == .dark
            ? Color(red: 10 / 255, green: 106 / 255, blue: 225 / 255)
            : Color(red: 0, green: 98 / 255, blue: 209 / 255)
    }

    private func performSwipeAction(_ action: String, on item: ConversationListItem) {
        guard let action = ConversationListAction(rawValue: action) else { return }
        perform(action, on: item)
    }

    private var isLoaded: Bool {
        let chatAvailability =
            store.state.listAvailability[
                archivedMode ? .archivedChats : .activeChats] ?? .absent
        let threadAvailability =
            store.state.listAvailability[
                archivedMode ? .archivedThreads : .activeThreads] ?? .absent
        return (!scope.includesChats || chatPhase == .loaded || chatAvailability.isComplete)
            && (!includesThreads || threadPhase == .loaded || threadAvailability.isComplete)
    }

    private func perform(_ action: ConversationListAction, on item: ConversationListItem) {
        guard store.canFetchHistory, store.pendingListAction(for: item.id) == nil else { return }
        revealedConversationID = nil
        if action == .notificationSettings, case .chat(let chat) = item {
            notificationChat = chat
            return
        }
        if action == .archive || action == .unarchive {
            archiveConfirmation = ArchiveConfirmation(
                conversation: item.id, action: action, context: archiveConfirmationContext)
            return
        }
        Task { await store.performListAction(action, conversation: item.id) }
    }

    private func confirmArchiveAction(_ confirmation: ArchiveConfirmation) {
        // SwiftUI may clear the presentation binding before invoking the button.
        // Validate the captured scope/account, not the now-dismissed UI state.
        guard confirmation.context == archiveConfirmationContext else { return }
        archiveConfirmation = nil
        Task {
            guard store.currentUserProfile?.uid == confirmation.context.currentUserID else {
                return
            }
            await store.performListAction(
                confirmation.action, conversation: confirmation.conversation)
        }
    }

    private func loadScope() async {
        async let chats: Void = loadChatsIfNeeded()
        async let threads: Void = loadThreadsIfNeeded()
        async let requests: Void = loadFriendRequestsIfNeeded()
        _ = await (chats, threads, requests)
    }

    private func loadFriendRequestsIfNeeded() async {
        guard includesFriendRequests, store.canFetchHistory else { return }
        await store.friendRequestInbox.load()
    }

    private func refreshFriendRequestsIfNeeded() async {
        guard includesFriendRequests, store.canFetchHistory else { return }
        if scope == .messages, store.joinRequestInbox.failed { store.joinRequestInbox.refresh() }
        await store.friendRequestInbox.refresh()
    }

    private func loadChatsIfNeeded() async {
        guard scope.includesChats else { return }
        if archivedMode {
            await store.loadArchivedChats()
        } else {
            async let active: Void = store.loadActiveChats()
            async let archived: Void = store.loadArchivedChats()
            _ = await (active, archived)
        }
    }

    private func loadThreadsIfNeeded() async {
        guard includesThreads else { return }
        if archivedMode {
            await store.loadArchivedThreads()
        } else {
            async let active: Void = store.loadActiveThreads()
            async let archived: Void = store.loadArchivedThreads()
            _ = await (active, archived)
        }
    }
}

enum ConversationListRefresh {
    case nativePull, manual
}

/// Only the visible projection owns progress, even while another list stays mounted.
struct ConversationListLoadStatus {
    let state: ChatState
    let scope: ConversationListScope
    var archivedMode = false
    var showThreadsInMessages = true
    var refresh: ConversationListRefresh?
    var canFetchHistory = true
    var isActive = true

    private var chatPhase: ChatListLoadPhase {
        archivedMode ? state.archivedChatListLoadPhase : state.chatListLoadPhase
    }

    private var threadPhase: ChatListLoadPhase {
        archivedMode ? state.archivedThreadListLoadPhase : state.threadListLoadPhase
    }

    private var includesThreads: Bool {
        scope.includesThreads(showThreadsInMessages: showThreadsInMessages)
    }

    private var hasBaseline: Bool {
        let chat = state.listAvailability[archivedMode ? .archivedChats : .activeChats] ?? .absent
        let thread =
            state.listAvailability[archivedMode ? .archivedThreads : .activeThreads] ?? .absent
        return (scope.includesChats && chat != .absent) || (includesThreads && thread != .absent)
    }

    private var isPaging: Bool {
        (scope.includesChats
            && state.savedListPagePhases[archivedMode ? .archivedChats : .activeChats] == .loading)
            || (includesThreads
                && state.savedListPagePhases[archivedMode ? .archivedThreads : .activeThreads]
                    == .loading)
    }

    private var hasInitialFailure: Bool {
        (scope.includesChats && chatPhase == .failed)
            || (includesThreads && threadPhase == .failed)
    }

    private var hasFailure: Bool {
        (scope.includesChats
            && (chatPhase == .failed
                || (archivedMode
                    ? state.archivedChatListRefreshFailed : state.chatListRefreshFailed)))
            || (includesThreads
                && (threadPhase == .failed
                    || (archivedMode
                        ? state.archivedThreadListRefreshFailed : state.threadListRefreshFailed)))
    }

    private var isLoading: Bool {
        (scope.includesChats && (chatPhase == .idle || chatPhase == .loading))
            || (includesThreads && (threadPhase == .idle || threadPhase == .loading))
    }

    var showsRetry: Bool {
        guard isActive, refresh == nil else { return false }
        return !canFetchHistory
            || (hasFailure && !isLoading && (connection == nil || hasInitialFailure))
    }

    enum Activity {
        case connecting, reconnecting, unavailable, initial, refreshing, requests, page, manual

        var label: LocalizedStringKey {
            switch self {
            case .connecting: "Connecting…"
            case .reconnecting: "Reconnecting…"
            case .unavailable: "Can’t connect right now. Retrying…"
            case .initial: "Loading conversations"
            case .refreshing, .manual: "Refreshing…"
            case .requests: "Loading requests…"
            case .page: "Loading conversations…"
            }
        }

        var showsLabel: Bool {
            switch self {
            case .connecting, .reconnecting, .unavailable, .refreshing: true
            default: false
            }
        }
    }

    private var connection: Activity? {
        switch state.realtimeStatus {
        case .idle, .connected: nil
        case .connecting: .connecting
        case .reconnecting: .reconnecting
        case .unavailable: .unavailable
        }
    }

    func activity(loadingRequests: Bool) -> Activity? {
        guard isActive else { return nil }
        if refresh != nil { return .manual }
        if canFetchHistory {
            if let connection, !showsRetry { return connection }
            if isLoading { return hasBaseline ? .refreshing : .initial }
            if loadingRequests, !archivedMode, scope == .messages || scope == .dms {
                return .requests
            }
        }
        return isPaging ? .page : nil
    }
}

struct ConversationListProgress: ViewModifier {
    static let height: CGFloat = 52
    let status: ConversationListLoadStatus
    @ObservedObject var inbox: FriendRequestInbox
    let scrollScope: ConversationListScrollScope
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
        @Environment(\.conversationListHeaderClearance) private var headerClearance
    #endif

    func body(content: Content) -> some View {
        let activity = status.activity(loadingRequests: inbox.isLoading && inbox.requests.isEmpty)
        #if os(iOS)
            // UIRefreshControl already holds the rows down during a native pull.
            // Only non-gesture work needs extra scroll content clearance.
            let clearance = headerClearance ?? 0
            let reservesSpace = activity != nil && status.refresh != .nativePull
            content
                .contentMargins(
                    .top, clearance + (reservesSpace ? Self.height : 0), for: .scrollContent
                )
                .overlay(alignment: .top) {
                    if status.isActive {
                        indicator(activity)
                            .background {
                                if activity != nil && scrollScope.hasScrolledBehindHeader {
                                    Rectangle().fill(.regularMaterial)
                                }
                            }
                            .padding(.top, clearance)
                            .allowsHitTesting(false)
                    }
                }
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.2), value: status.refresh == .manual
                )
        #else
            content
                .safeAreaInset(edge: .top, spacing: 0) {
                    indicator(activity)
                        .background(.regularMaterial)
                }
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.2), value: status.refresh == .manual
                )
        #endif
    }

    @ViewBuilder
    private func indicator(_ activity: ConversationListLoadStatus.Activity?) -> some View {
        if let activity {
            HStack(spacing: ChahuaTheme.Spacing.small) {
                ProgressView()
                    .controlSize(.large)
                    .scaleEffect(0.75)
                    .tint(.accentColor)
                if activity.showsLabel {
                    Text(activity.label)
                        .font(.caption)
                        .foregroundStyle(ChahuaTheme.secondaryText)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(activity.label)
            .transition(.identity)
        } else {
            #if os(iOS)
                let progress = scrollScope.pull.progress
                if progress > 0 {
                    ZStack {
                        ForEach(0..<8) { index in
                            Capsule(style: .circular)
                                .frame(width: 3, height: 9)
                                .offset(y: -9.5)
                                .rotationEffect(.degrees(Double(index) * 45))
                                .opacity(min(1, max(0, progress * 8 - CGFloat(index))))
                        }
                    }
                    .foregroundStyle(Color.accentColor)
                    .opacity(progress)
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.height)
                    .accessibilityHidden(true)
                    .transition(.identity)
                }
            #endif
        }
    }
}

/// macOS List installs a hosting graph and automatic table-height machinery per
/// cell. A lazy SwiftUI scroll stack keeps the same variable-height row content
/// in one scrolling tree. iOS retains List's platform interaction and safe areas.
private struct ConversationListViewport<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(macOS)
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0, content: content)
            }
        #else
            List(content: content)
                .listStyle(.plain)
        #endif
    }
}
