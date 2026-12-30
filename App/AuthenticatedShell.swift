import ChahuaAPI
import SwiftUI

#if os(iOS)
    import UIKit
#endif

/// Authenticated navigation boundary.
///
/// This view owns signed-in navigation state; feature stores own server data.
struct AuthenticatedShell: View {
    @ObservedObject var chatStore: ChatStore
    let globalSearchHistory: GlobalSearchHistoryStore
    @ObservedObject var notifications: PushNotificationCoordinator
    let notificationSceneID: UUID
    let me: MeResponse
    let isSigningOut: Bool
    let onSignOut: () -> Void
    var pendingURL: Binding<URL?> = .constant(nil)

    @State private var selectedScope: ConversationListScope = .messages
    @State private var archivedScope: ConversationListScope = .messages
    @Environment(\.conversationDisplayValues) private var displayValues
    private var showThreadsInMessages: Bool { displayValues.showThreadsInMessages }
    @AppStorage(ConversationListPreferences.unreadBadgeColorStorageKey)
    private var unreadBadgeColorRawValue = ConversationListPreferences.defaultUnreadBadgeColor
        .rawValue
    @State private var listPath: [NavigationRoute] = []
    @State private var detailNavigation = ConversationDetailNavigation()
    @State private var conversationReadRoute = ConversationReadRoute()
    private var selectedConversationID: ConversationKey? {
        get { detailNavigation.conversation }
        nonmutating set { detailNavigation.conversation = newValue }
    }
    @State private var showsSettings = false
    @State private var isVisible = false
    @State private var messageNavigation: MessageNavigation?
    @State private var messageSearch: MessageSearchSession?
    private var detailRoutes: [DetailRoute] {
        get { detailNavigation.path }
        nonmutating set { detailNavigation.path = newValue }
    }
    @State private var showsInspector = false
    #if os(macOS)
        private var inspectorPreferenceKey: String {
            "chatInspector.\(AppConfiguration.applicationURL.absoluteString).\(me.uid)"
        }
    #endif
    @State private var newlyCreatedGroupID: String?
    @State private var isUpdatingHeaderMute = false
    @State private var forwardThreadAction: ForwardThreadAction?
    @State private var threadInfoAction: ThreadInfoAction?
    @State private var feature: FeatureDestination?
    @State private var profilePath: [UserProfileRoute] = []
    @State private var nestedProfile: UserProfileRoute?
    @State private var inspectorProfile: UserProfileRoute?
    @State private var navigationError: String?
    @State private var failedLink: FailedChatLink?
    @StateObject private var listPresentation = ConversationListPresentation()
    @State private var navigationActions = ShellNavigationActions()
    @StateObject private var featureExitGuard = FormExitGuard()
    @StateObject private var groupExitGuard = FormExitGuard()
    @StateObject private var messageEditExitCoordinator = MessageEditExitCoordinator()
    @State private var declinedNotificationIDs = Set<UUID>()
    @State private var retainedSplitPresentation: Bool?
    @State private var isSearchPresented = false
    @State private var sidebarSearch: GlobalSearchModel?
    @State private var sidebarSearchActivation: SidebarSearchActivation?
    @State private var sidebarSearchFocusRequest = 0
    @State private var showsMessageSearch = false

    private enum FeatureDestination: Hashable, Identifiable {
        case createGroup
        case joinGroup(String)
        case profile(UserProfileRoute)
        case requestProfile(FriendRequestProfileContext)
        var id: Self { self }

        var showsDoneButton: Bool {
            switch self {
            case .profile, .requestProfile, .createGroup: false
            default: true
            }
        }
    }

    @Environment(\.scenePhase) private var scenePhase

    private enum NavigationRoute: Hashable {
        case archive
        case conversation(ConversationKey)
        case group(GroupRoute)
        case friendRequests(FriendRequestRoute)
    }

    private enum FriendRequestRoute: Hashable {
        case list
        case profile(FriendRequestProfileContext)
    }

    private typealias GroupRoute = ConversationDetailNavigation.GroupRoute
    private typealias DetailRoute = ConversationDetailNavigation.Route

    private var isBrowsingArchived: Bool { listPath.first == .archive }

    private var isBrowsingFriendRequests: Bool {
        listPath.contains {
            if case .friendRequests = $0 { return true }
            return false
        }
    }

    // Request/profile destinations push above the sidebar, never into chat detail.
    private var friendRequestPath: Binding<[FriendRequestRoute]> {
        Binding(
            get: {
                listPath.compactMap {
                    guard case .friendRequests(let route) = $0 else { return nil }
                    return route
                }
            },
            set: { routes in
                listPath =
                    (isBrowsingArchived ? [.archive] : [])
                    + routes.map(NavigationRoute.friendRequests)
            })
    }

    private var unreadBadgeColor: ConversationUnreadBadgeColor {
        ConversationUnreadBadgeColor(rawValue: unreadBadgeColorRawValue)
            ?? ConversationListPreferences.defaultUnreadBadgeColor
    }

    private func scopeBinding(archived: Bool) -> Binding<ConversationListScope> {
        Binding(
            get: {
                archived ? archivedScope : selectedScope
            },
            set: { scope in
                if archived {
                    archivedScope = scope
                } else {
                    selectedScope = scope
                }
            })
    }

    /// Opens a chat timeline positioned at one message.
    ///
    /// Notification payloads are unauthorized hints whose chat is resolved by
    /// `ChatStore.chatForNotification`; search results already carry their chat.
    private struct MessageNavigation {
        let id = UUID()
        let conversation: ConversationKey
        let messageID: MessageID
        let userID: Int32
        let notificationRoute: PushNotificationRoute?
        var requestID = UUID()
        var chat: ChatListItem?
        var failed = false

        init(notification route: PushNotificationRoute, userID: Int32) {
            conversation = route.conversation
            messageID = route.messageID
            self.userID = userID
            notificationRoute = route
        }

        /// Thread replies open through `ThreadNavigation` so Back returns to the chat.
        init(searchResult message: MessageResponse, in chat: ChatListItem, userID: Int32) {
            conversation = .init(chatID: chat.id, threadID: nil)
            messageID = message.id
            self.userID = userID
            notificationRoute = nil
            self.chat = chat
        }
    }

    private struct ThreadNavigation {
        /// View identity: each navigation rebuilds the thread timeline at its position.
        let id = UUID()
        let chat: ChatListItem
        let rootID: String
        var title: String
        var initialMessageID: MessageID?
        var preview: MessagePreview?
        /// Timeline navigation already has the authoritative root; reuse its author in the header.
        var root: MessageResponse?
        var key: ConversationKey { .init(chatID: chat.id, threadID: rootID) }
    }

    /// Search state retained for the selected chat while its search surface is closed.
    private struct MessageSearchSession {
        let chat: ChatListItem
        let model: MessageSearchModel
    }

    private struct SidebarSearchActivation {
        let id = UUID()
        let destination: GlobalSearchDestination
    }

    @State private var openedThread: ThreadNavigation?
    private var threadPath: [ConversationKey] {
        detailRoutes.compactMap {
            guard case .thread(let key) = $0 else { return nil }
            return key
        }
    }

    private var groupPath: [GroupRoute] {
        detailRoutes.compactMap {
            guard case .group(let route) = $0 else { return nil }
            return route
        }
    }
    @State private var threadSubscription: ThreadSubscriptionModel?

    private var isShellVoiceCovered: Bool {
        showsSettings || feature != nil || inspectorProfile != nil
    }

    private var voiceHeaderRoute: VoicePlaybackHeaderRoute {
        VoicePlaybackHeaderRoute(currentUserID: me.uid, chatName: voiceSourceChatName) {
            message, accepted, unavailable in
            Task {
                await openVoiceSource(message, onAccepted: accepted, onUnavailable: unavailable)
            }
        }
    }

    private func voiceSourceChatName(_ id: String) -> String? {
        let state = chatStore.state
        if let chat = state.chats.first(where: { $0.id == id })
            ?? state.archivedChats.first(where: { $0.id == id })
        {
            return chat.chatDisplayName
        }
        if let thread = state.threads.first(where: { $0.chatId == id })
            ?? state.archivedThreads.first(where: { $0.chatId == id })
        {
            return thread.chatName
        }
        return chatStore.groupInfoByChatID[id]?.name
    }

    var body: some View {
        ScrollPerformanceTrace.logChanges(Self.self)
        ScrollPerformanceTrace.event("Shell.Body")
        bindNavigationActions()
        return Group {
            #if os(macOS)
                adaptiveLayout
            #else
                GeometryReader { geometry in
                    let wantsSplit = geometry.size.width >= ChatSplitMetrics.splitThreshold
                    Group {
                        if retainedSplitPresentation ?? wantsSplit {
                            adaptiveLayout
                        } else {
                            if UserProfilePresentation.usesModal {
                                ChatInspectorLayout(
                                    isPresented: inspectorPresentation,
                                    freezesPresentation: groupExitGuard.isProtected
                                ) {
                                    listNavigation(includesDetail: true)
                                } inspector: {
                                    inspectorContent
                                }
                                .onChange(of: selectedConversationID) { _, _ in
                                    showsInspector = false
                                    inspectorProfile = nil
                                }
                            } else {
                                listNavigation(includesDetail: true)
                            }
                        }
                    }
                    .environment(\.conversationListBottomSafeArea, geometry.safeAreaInsets.bottom)
                    .onChange(of: wantsSplit, initial: true) { _, value in
                        if !groupExitGuard.isProtected { updateSplitPresentation(value) }
                    }
                    .onChange(of: groupExitGuard.isProtected) { _, protected in
                        if !protected { updateSplitPresentation(wantsSplit) }
                    }
                }
                .modifier(ChatComposerKeyboardLayout())
            #endif
        }
        .voicePlaybackCovered(isShellVoiceCovered)
        .onPreferenceChange(ForwardThreadActionKey.self) { forwardThreadAction = $0 }
        .onPreferenceChange(ThreadInfoActionKey.self) { threadInfoAction = $0 }
        .environment(\.openUserProfile, navigationActions.openProfile)
        .environment(\.openGroupInvite, navigationActions.openInvite)
        .environment(\.messageEditExitCoordinator, messageEditExitCoordinator)
        .environment(\.openDiscussion, openDiscussion)
        .onReceive(chatStore.conversationMessages.changes, perform: updateOpenedThread)
        .sheet(
            item: $feature,
            onDismiss: {
                if feature == nil {
                    featureExitGuard.invalidate()
                    profilePath.removeAll()
                    nestedProfile = nil
                    // Present after the sheet closes so the selection change has already
                    // cleared the previous inspector, including on compact iPad.
                    if let createdID = newlyCreatedGroupID, !showsInspector, groupPath.isEmpty {
                        if selectedInfoChat?.id == createdID {
                            infoAction?()
                        } else {
                            newlyCreatedGroupID = nil
                        }
                    }
                }
            }
        ) { destination in
            Group {
                if destination == .createGroup {
                    featureDestination(destination)
                        .voicePlaybackHeader()
                } else {
                    NavigationStack(path: $profilePath) {
                        featureDestination(destination)
                            .voicePlaybackHeader()
                            .navigationDestination(for: UserProfileRoute.self) { route in
                                UserProfileView(
                                    uid: route.uid, currentUserID: me.uid, store: chatStore,
                                    sourceGroupID: route.groupID, onOpenChat: openChat
                                )
                                .voicePlaybackHeader()
                            }
                            .toolbar {
                                if destination.showsDoneButton {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button("Done") { setFeature(nil) }
                                    }
                                }
                            }
                    }
                }
            }
            .modifier(
                UserProfilePresentation(
                    route: $nestedProfile, currentUserID: me.uid, store: chatStore,
                    onOpenChat: openChat)
            )
            .environment(\.openUserProfile, navigationActions.openProfile)
            .environment(\.openGroupInvite, navigationActions.openInvite)
            .modifier(
                FeatureModalSizing(
                    isCreation: destination == .createGroup,
                    isProfile: {
                        switch destination {
                        case .profile, .requestProfile: true
                        default: false
                        }
                    }())
            )
            .interactiveDismissDisabled(featureExitGuard.isProtected)
            .formDiscardConfirmation(featureExitGuard)
            #if os(macOS)
                .onExitCommand { setFeature(nil) }
            #endif
            #if os(macOS)
                .modifier(TimelineInteractionOverlayRoot())
            #endif
        }
        #if os(macOS)
            .background {
                Button("Search conversations") { presentSidebarSearch() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(isSigningOut)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
            // The detail editor can own focus while Archived is visible. Install
            // Escape at the shell boundary as well as the standalone sidebar,
            // without taking it from sheets or a pushed detail destination.
            .onExitCommand {
                if isBrowsingArchived, !isBrowsingFriendRequests, feature == nil,
                    !showsSettings, !isSearchPresented, detailRoutes.isEmpty
                {
                    closeArchived()
                }
            }
        #endif
        #if os(macOS)
            .navigationTitle(Text(verbatim: windowTitle))
        #endif
        .sheet(item: $failedLink) { failure in
            VStack(spacing: 16) {
                if failure.canRetry {
                    ChahuaRecoverableErrorView(
                        title: "Unable to open",
                        message: "Check your connection and try again.", retryTitle: "Retry"
                    ) {
                        failedLink = nil
                        pendingURL.wrappedValue = failure.url
                    }
                } else {
                    ChahuaEmptyStateView(
                        title: "Unable to open",
                        message: "This conversation is no longer available.", systemImage: "lock")
                }
                Button("Close", role: .cancel) { failedLink = nil }
            }.padding().frame(minWidth: 280, minHeight: 240)
        }
        .task(id: pendingURL.wrappedValue) {
            guard let url = pendingURL.wrappedValue else { return }
            requestIncomingURL(url)
        }
        .task(id: sidebarSearchActivation?.id) {
            guard let activation = sidebarSearchActivation else { return }
            await openSidebarSearchResult(activation)
        }
        .alert(
            "Unable to open",
            isPresented: Binding(
                get: { navigationError != nil },
                set: { if !$0 { navigationError = nil } })
        ) {
            Button("OK", role: .cancel) { navigationError = nil }
        } message: {
            Text(navigationError ?? "")
        }
        .onChange(of: showsInspector || !groupPath.isEmpty) { _, visible in
            if !visible { newlyCreatedGroupID = nil }
        }
        .onChange(of: chatStore.state) { _, state in
            guard let selectedConversationID, messageNavigation == nil else { return }
            let loaded =
                selectedConversationID.threadID == nil
                ? (isBrowsingArchived ? state.archivedChatListLoadPhase : state.chatListLoadPhase)
                    == .loaded
                : (isBrowsingArchived
                    ? state.archivedThreadListLoadPhase : state.threadListLoadPhase) == .loaded
            if loaded && selectedConversation == nil {
                invalidateFormGuards()
                performSelectConversation(nil)
            }
        }
        .task(id: notifications.pendingNavigation?.id) { claimNotification() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { claimNotification() }
        }
        .task(id: messageNavigation?.requestID) { await resolveNotification() }
        .onChange(of: me.uid) { _, _ in
            invalidateFormGuards()
            failedLink = nil
            performSelectConversation(nil)
            declinedNotificationIDs.removeAll()
            showsSettings = false
            listPath.removeAll()
            feature = nil
            profilePath.removeAll()
            nestedProfile = nil
            inspectorProfile = nil
            listPresentation.reset()
            VoicePlaybackSession.shared.stop()
            VoicePlaybackController.stopAll()
            archivedScope = .messages
            closeSidebarSearch()
            sidebarSearch = nil
        }
        .onChange(of: chatStore.sessionRevision) { _, _ in
            invalidateFormGuards()
            performSelectConversation(nil)
            feature = nil
            listPath.removeAll()
            showsInspector = false
            declinedNotificationIDs.removeAll()
            closeSidebarSearch()
            sidebarSearch = nil
        }
        .onAppear {
            bindNavigationActions()
            isVisible = true
            reportVisibleConversation()
        }
        .onChange(of: visibleConversation) { _, _ in reportVisibleConversation() }
        .onChange(of: readScopeSelection) { previous, _ in
            if let previous { conversationReadRoute.leave(previous) }
        }
        .onChange(of: headerThreadKey, initial: true) { _, key in
            guard threadSubscription?.key != key else { return }
            threadSubscription = key.flatMap { key in
                key.threadID.map {
                    ThreadSubscriptionModel(chatID: key.chatID, threadID: $0, store: chatStore)
                }
            }
        }
        .onDisappear {
            invalidateFormGuards()
            navigationActions.clear()
            isVisible = false
            notifications.setVisibleConversation(sceneID: notificationSceneID, conversation: nil)
        }
        .sheet(
            isPresented: Binding(
                get: { showsSettings && !usesAccountHero },
                set: { showsSettings = $0 }
            )
        ) {
            #if os(macOS)
                settings
                    .frame(minWidth: 760, idealWidth: 880, minHeight: 540, idealHeight: 680)
                    .presentationCornerRadius(20)
            #else
                if #available(iOS 18, *) {
                    settings
                        .frame(idealWidth: 940, idealHeight: 720)
                        .presentationSizing(.fitted)
                        .presentationCornerRadius(28)
                } else {
                    settings
                        .frame(minWidth: 320, idealWidth: 940, minHeight: 520, idealHeight: 720)
                        .presentationCornerRadius(28)
                }
            #endif
        }
        #if os(iOS)
            .modifier(
                AccountProfilePresentation(
                    isPresented: showsSettings && usesAccountHero,
                    avatarURL: me.avatarUrl.flatMap(URL.init(string:)),
                    displayName: me.username
                ) {
                    settings
                })
        #endif
        #if os(macOS)
            .background {
                MacVoicePlaybackShortcut().frame(width: 0, height: 0)
            }
        #endif
        .modifier(ImageDetailPresentation(messages: chatStore.conversationMessages))
        .environment(\.voicePlaybackHeaderRoute, voiceHeaderRoute)
        .environment(\.conversationReadRoute, conversationReadRoute)
    }

    private var inspectorContent: some View {
        NavigationStack {
            if let chat = selectedInfoChat {
                GroupInfoView(
                    chat: chat, currentUserID: me.uid, store: chatStore,
                    exitGuard: groupExitGuard,
                    onLeave: {
                        if selectedConversationID?.chatID == chat.id {
                            invalidateFormGuards()
                            performSelectConversation(nil)
                        }
                    },
                    onSearch: { openMessageSearch(in: chat) },
                    onOpenMessage: { openMessageTarget($0, in: chat) },
                    onOpenThread: {
                        openThread($0, in: chat)
                    },
                    isInspector: true,
                    onClose: {
                        setInspectorPresented(false)
                    }, justCreated: newlyCreatedGroupID == chat.id
                )
                .id(chat.id)
            }
        }
        .environment(\.closeGroupPanel, { setInspectorPresented(false) })
        .environment(\.chatHeaderInset, 0)
        .interactiveDismissDisabled(groupExitGuard.isProtected)
        .formDiscardConfirmation(groupExitGuard)
        #if os(macOS)
            .onExitCommand { setInspectorPresented(false) }
        #endif
        .environment(\.openUserProfile, { inspectorProfile = $0 })
        .modifier(
            UserProfilePresentation(
                route: $inspectorProfile, currentUserID: me.uid, store: chatStore,
                onOpenChat: { chat in
                    openChat(chat)
                }))
    }

    private func bindNavigationActions() {
        guard !isSigningOut else {
            navigationActions.clear()
            return
        }
        navigationActions.profileHandler = openProfile
        navigationActions.inviteHandler = { setFeature(.joinGroup($0)) }
    }

    private var adaptiveLayout: some View {
        ChatSplitLayout(hasSelection: selectedConversationID != nil) { _ in
            #if os(iOS)
                // Archive pushes within the sidebar without changing the split detail selection.
                listNavigation(includesDetail: false)
            #else
                NavigationStack(path: friendRequestPath) {
                    macSidebar
                        .navigationDestination(for: FriendRequestRoute.self) { route in
                            friendRequestDestination(route)
                        }
                }
            #endif
        } detail: { isSplit in
            let pushFromRoot: PushSplitDetail = splitDetailPush(from: nil)
            ChatInspectorLayout(
                isPresented: sidePanelPresentation,
                freezesPresentation: groupExitGuard.isProtected,
                overlaysWhenNarrow: showsMessageSearch
            ) {
                NavigationStack(path: detailPath) {
                    splitConversationSurface(thread: nil, isSplit: isSplit)
                        #if os(iOS)
                            .modifier(ChatKeyboardSafeArea())
                        #endif
                        .environment(\.pushSplitDetail, pushFromRoot)
                        .navigationDestination(for: DetailRoute.self) { route in
                            splitDetailPage(route, isSplit: isSplit)
                                #if os(iOS)
                                    .modifier(ChatKeyboardSafeArea())
                                #endif
                                .environment(\.pushSplitDetail, splitDetailPush(from: route))
                        }
                }
            } inspector: {
                sidePanelContent
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    if isSearchPresented { closeSidebarSearch() }
                }
            )
            .onChange(of: selectedConversationID) { _, selection in
                #if os(macOS)
                    showsInspector =
                        selection != nil && selectedInfoChat != nil && threadPath.isEmpty
                        && !showsMessageSearch
                        && UserDefaults.standard.bool(forKey: inspectorPreferenceKey)
                #else
                    showsInspector = false
                #endif
            }
            .onChange(of: threadPath) { _, path in
                if !path.isEmpty { showsInspector = false }
            }
        }
    }

    private var detailPath: Binding<[DetailRoute]> {
        Binding(
            get: { detailRoutes },
            set: { path in requestNavigation { detailRoutes = path } })
    }

    /// Bind pushes to the page and conversation that created them. A delayed
    /// message lookup must not reopen the previous chat after sidebar selection.
    private func splitDetailPush(from source: DetailRoute?) -> PushSplitDetail {
        let conversation = selectedConversationID
        return { destination in
            guard !isSigningOut else { return }
            requestNavigation(
                leavesFeature: false, leavesGroup: false,
                isCurrent: {
                    detailNavigation.canPush(from: source, in: conversation)
                },
                { detailRoutes.append(.destination(destination)) }
            )
        }
    }

    @ViewBuilder
    private func splitDetailPage(_ route: DetailRoute, isSplit: Bool) -> some View {
        switch route {
        case .thread(let key):
            splitConversationSurface(thread: key, isSplit: isSplit)
        case .group(let route):
            groupDestination(route)
        case .destination(.records(let records)):
            ForwardedRecordsView(session: records.session, bundleID: records.bundleID)
        case .destination(.message(let chat, let message)):
            ChatDetailPresentation(
                chat: chat, currentUserID: me.uid, store: chatStore,
                threadID: message.replyRootId, initialPosition: .message(message.id),
                onOpenThread: isSigningOut ? nil : { openThread($0, in: chat) })
        case .destination(.conversation(let chat)):
            ChatDetailPresentation(chat: chat, currentUserID: me.uid, store: chatStore)
        }
    }

    private func removeGroupDestinations() {
        if let firstGroup = detailRoutes.firstIndex(where: {
            if case .group = $0 { true } else { false }
        }) {
            detailRoutes.removeSubrange(firstGroup...)
        }
    }

    private func splitConversationSurface(thread: ConversationKey?, isSplit: Bool) -> some View {
        // The Mac window toolbar occupies the same area as the floating header.
        // Give the header both actions when a thread has a parent chat inspector.
        #if os(macOS)
            let usesThreadHeader = isSplit && headerThreadKey != nil
        #else
            let usesThreadHeader = false
        #endif
        let inspectorAction: (() -> Void)? =
            isSplit && selectedInfoChat != nil
            ? { setInspectorPresented(!showsInspector) } : nil
        return Group {
            if let thread {
                threadDestination(thread)
            } else {
                detailContent
            }
        }
        .environment(\.threadInfoInHeader, usesThreadHeader)
        .modifier(
            ChatHeaderOverlay(isVisible: selectedConversationID != nil) {
                ChatPresenceContent(presence: chatStore.presence) { presence in
                    ChatFloatingHeader(
                        title: thread == nil
                            ? selectedTitle
                            : openedThread.map(threadTitle) ?? AppLanguage.localized("Thread"),
                        subtitle: headerThreadKey == nil
                            ? ChatPresenceDisplay.subtitle(
                                for: selectedInfoChat, in: presence, isChatHeader: true)
                            : threadParentTitle,
                        onBack: thread != nil
                            ? popThread : isSplit ? nil : { selectConversation(nil) },
                        onClose: nil,
                        onOpenInfo: usesThreadHeader
                            ? inspectorAction : inspectorAction ?? infoAction,
                        onThreadInfo: usesThreadHeader ? infoAction : nil,
                        onSearch: searchAction,
                        isSearchPresented: showsMessageSearch,
                        notificationChat: headerNotificationChat,
                        notificationDefaults: chatStore.state.notificationDefaults,
                        onUpdateNotifications: { chat, request in
                            Task { await updateHeaderNotifications(chat, request: request) }
                        },
                        isUpdatingMute: isUpdatingHeaderMute,
                        isInspectorPresented: showsInspector,
                        onForward: forwardThreadAction?.conversation == headerThreadKey
                            ? forwardThreadAction?.perform : nil,
                        trailingIsControl: headerThreadKey != nil,
                        backBadgeCount: backBadgeCount,
                        backBadgeShowsMessageCount:
                            chatStore.state.mainUnread?.showUnreadMessageCount ?? false,
                        leadingAvatar: headerLeading(for: headerThreadKey)
                    ) {
                        headerTrailing(for: headerThreadKey)
                    }
                }
                .presenceScope(
                    ChatPresenceDisplay.scope(for: thread == nil ? selectedInfoChat : nil),
                    store: chatStore
                )
                .padding(.horizontal, chatHeaderHorizontalInset)
                #if os(iOS)
                    .padding(.vertical, 12)
                #endif
            }
        )
        // The shell's Back belongs to the detail pane, not the macOS window toolbar.
        .navigationBarBackButtonHidden(true)
        #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    #if os(iOS)
        private func updateSplitPresentation(_ isSplit: Bool) {
            if !isSplit,
                let firstSplitOnly = detailRoutes.firstIndex(where: {
                    if case .destination = $0 { true } else { false }
                })
            {
                detailRoutes.removeSubrange(firstSplitOnly...)
            }
            retainedSplitPresentation = isSplit
        }

        private func listNavigation(includesDetail: Bool) -> some View {
            NavigationStack(path: includesDetail ? phonePath : $listPath) {
                // The active root stays active underneath the pushed archive list.
                chatList(archived: false, showsVoiceHeader: includesDetail)
                    .modifier(ChatKeyboardSafeArea())
                    .navigationDestination(for: NavigationRoute.self) { route in
                        switch route {
                        case .archive:
                            chatList(archived: true, showsVoiceHeader: includesDetail)
                                .modifier(ChatKeyboardSafeArea())
                                .background(ConversationSwipeBack(allowsContentSwipeBack: false))
                        case .friendRequests(let route):
                            if includesDetail {
                                friendRequestDestination(route).voicePlaybackHeader()
                            } else {
                                friendRequestDestination(route)
                            }
                        case .conversation(let key):
                            Group {
                                if openedThread?.key == key {
                                    threadDestination(key)
                                } else {
                                    detailContent
                                }
                            }
                            // iPhone conversations draw the same header as the split
                            // layout instead of the system bar: the system back button
                            // cannot show the unread pill (as Messages and Telegram do).
                            // UIKit still owns push/pop; `ConversationSwipeBack` keeps
                            // swipe-back working with the bar hidden.
                            .modifier(
                                ChatHeaderOverlay {
                                    ChatPresenceContent(presence: chatStore.presence) { presence in
                                        ChatFloatingHeader(
                                            title: openedThread?.key == key
                                                ? openedThread.map(threadTitle)
                                                    ?? AppLanguage.localized("Thread")
                                                : selectedTitle,
                                            subtitle: key.threadID == nil
                                                ? ChatPresenceDisplay.subtitle(
                                                    for: selectedInfoChat, in: presence,
                                                    isChatHeader: true) : threadParentTitle,
                                            onBack: { popPhoneConversation(key) },
                                            onOpenInfo: infoAction,
                                            onSearch: searchAction,
                                            onForward: forwardThreadAction?.conversation == key
                                                ? forwardThreadAction?.perform : nil,
                                            trailingIsControl: key.threadID != nil,
                                            backBadgeCount: chatStore.backBadgeCount(
                                                excludingChatID: key.chatID),
                                            backBadgeShowsMessageCount:
                                                chatStore.state.mainUnread?.showUnreadMessageCount
                                                ?? false,
                                            leadingAvatar: headerLeading(for: key)
                                        ) {
                                            headerTrailing(for: key)
                                        }
                                    }
                                    .presenceScope(
                                        ChatPresenceDisplay.scope(
                                            for: key.threadID == nil ? selectedInfoChat : nil),
                                        store: chatStore
                                    )
                                    .padding(.horizontal, chatHeaderHorizontalInset)
                                    #if os(iOS)
                                        .padding(.vertical, 8)
                                    #endif
                                }
                            )
                            .toolbar(.hidden, for: .navigationBar)
                            .background(ConversationSwipeBack())
                            .modifier(ChatKeyboardSafeArea())
                        case .group(let route):
                            groupDestination(route)
                        }
                    }
            }
        }

        /// Back from a phone conversation: a thread pushed over its chat returns to
        /// the chat; anything else returns to the list.
        private func popPhoneConversation(_ key: ConversationKey) {
            if openedThread?.key == key {
                popThread()
            } else {
                selectConversation(nil)
            }
        }

        private var phonePath: Binding<[NavigationRoute]> {
            Binding(
                get: {
                    var path = listPath
                    if let selectedConversationID, !isBrowsingFriendRequests {
                        path.append(.conversation(selectedConversationID))
                        path.append(contentsOf: threadPath.map(NavigationRoute.conversation))
                        path.append(contentsOf: groupPath.map(NavigationRoute.group))
                    }
                    return path
                },
                set: { path in
                    let conversation = path.compactMap { route -> ConversationKey? in
                        guard case .conversation(let key) = route else { return nil }
                        return key
                    }.last
                    requestNavigation(
                        leavesMessageEdit: conversation
                            != (threadPath.last ?? selectedConversationID)
                    ) { performSetPhonePath(path) }
                }
            )
        }

        private func performSetPhonePath(_ path: [NavigationRoute]) {
            listPath = Array(
                path.prefix {
                    switch $0 {
                    case .archive, .friendRequests: true
                    case .conversation, .group: false
                    }
                })
            if isBrowsingFriendRequests { return }
            let conversations = path.dropFirst(listPath.count).compactMap {
                route -> ConversationKey? in
                guard case .conversation(let key) = route else { return nil }
                return key
            }
            if conversations.first != selectedConversationID {
                performSelectConversation(conversations.first)
            }
            detailRoutes =
                conversations.dropFirst().map(DetailRoute.thread)
                + path.compactMap {
                    guard case .group(let group) = $0 else { return nil }
                    return .group(group)
                }
        }
    #endif

    private func chatList(
        archived: Bool, active: Bool = true, showsVoiceHeader: Bool = false
    ) -> some View {
        let scope = scopeBinding(archived: archived)
        let list = ChatListView(
            store: chatStore,
            drafts: chatStore.drafts,
            currentUserID: me.uid,
            scope: scope,
            archivedMode: archived,
            showThreadsInMessages: showThreadsInMessages,
            onOpenArchived: openArchived,
            onOpenFriendRequestHistory: openFriendRequests,
            onOpenFriendRequest: openFriendRequest,
            badgeColor: unreadBadgeColor,
            presentation: listPresentation,
            isActive: active,
            showsListStatus: !isSearchPresented && archived == isBrowsingArchived
                && !isBrowsingFriendRequests,
            refreshesOnResume: !isSigningOut && !isSearchPresented && !showsSettings
                && feature == nil && !isBrowsingFriendRequests && archived == isBrowsingArchived
                && (!showsVoiceHeader || selectedConversationID == nil),
            onSearch: presentSidebarSearch,
            selectedConversationID: selectedConversationID,
            onSelectConversation: { selectConversation($0.id) }
        )
        #if os(macOS)
            return list
        #else
            let header =
                ConversationListHeader(
                    selection: scope,
                    badges: ConversationTabBadges(
                        summaries: chatStore.state.conversationUnreadSummaries,
                        archived: archived, showThreadsInMessages: showThreadsInMessages,
                        showUnreadMessageCount: chatStore.currentUserProfile?.showUnreadMessageCount
                            ?? false),
                    badgeColor: unreadBadgeColor,
                    isArchived: archived
                ) {
                    if archived {
                        CircularHeaderButton(systemImage: "chevron.backward", action: closeArchived)
                            .accessibilityLabel("Back to chats")
                    } else {
                        accountButton
                    }
                } actions: {
                    conversationSearchButton
                }
            return searchableList(list)
                .modifier(
                    ConversationListHeaderOverlay(isSearching: isSearchPresented) {
                        if !isSearchPresented {
                            VStack(spacing: 0) {
                                header
                                if showsVoiceHeader { VoicePlaybackHeaderRow() }
                            }
                        }
                    }
                )
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    private func searchableList(_ list: some View) -> some View {
        ZStack(alignment: .top) {
            list
                .opacity(isSearchPresented ? 0 : 1)
                .allowsHitTesting(!isSearchPresented)
                .accessibilityHidden(isSearchPresented)
            if isSearchPresented { sidebarSearchContent }
        }
    }

    @ViewBuilder
    private var sidebarSearchContent: some View {
        if let sidebarSearch {
            GlobalSearchView(
                model: sidebarSearch, focusRequest: sidebarSearchFocusRequest,
                onClose: closeSidebarSearch, isArchived: isBrowsingArchived,
                onActivate: activateSidebarSearch
            )
            .environment(\.canCreateGroup, chatStore.canCreateGroup)
        }
    }

    private func presentSidebarSearch() {
        guard !isSigningOut, feature == nil, !showsSettings else { return }
        if !isSearchPresented {
            let model =
                sidebarSearch
                ?? GlobalSearchModel(
                    store: chatStore, history: globalSearchHistory.account(me.uid))
            model.beginPresentation()
            sidebarSearch = model
        }
        sidebarSearchFocusRequest &+= 1
        if isBrowsingFriendRequests { listPath = isBrowsingArchived ? [.archive] : [] }
        isSearchPresented = true
    }

    private func closeSidebarSearch() {
        sidebarSearchActivation = nil
        isSearchPresented = false
    }

    private func activateSidebarSearch(_ destination: GlobalSearchDestination) {
        sidebarSearchActivation = SidebarSearchActivation(destination: destination)
    }

    private func openSidebarSearchResult(_ activation: SidebarSearchActivation) async {
        let revision = chatStore.sessionRevision
        let isCurrent = {
            sidebarSearchActivation?.id == activation.id && isSearchPresented
                && chatStore.sessionRevision == revision && !isSigningOut
                && feature == nil && !showsSettings
        }
        guard isCurrent() else { return }

        switch activation.destination {
        case .chat(let chatID):
            await resolveSidebarSearchRoute(
                isCurrent: isCurrent, unavailable: "This conversation is no longer available."
            ) {
                let chat: ChatListItem
                if let existing = chatStore.chat(id: chatID) {
                    chat = existing
                } else {
                    let info = try await chatStore.groupInfo(chatID: chatID)
                    chat = chatStore.groupChatSnapshot(info)
                }
                return { performOpenChat(chat) }
            }
        case .thread(let chatID, let rootID):
            await resolveSidebarSearchRoute(
                isCurrent: isCurrent, unavailable: "This thread is no longer available."
            ) {
                let (root, chat) = try await chatStore.resolveMessageLink(
                    chatID: chatID, messageID: rootID)
                guard !root.isDeleted || root.threadInfo != nil, root.replyRootId == nil else {
                    throw APIError.unexpectedResponse
                }
                return {
                    performOpenChat(chat)
                    performPushThread(threadNavigation(for: root, in: chat))
                }
            }
        case .message(let result):
            await resolveSidebarSearchRoute(
                isCurrent: isCurrent,
                unavailable: "This message is unavailable or you do not have access."
            ) {
                let (message, chat) = try await chatStore.resolveMessageLink(
                    chatID: result.chatId, messageID: result.id)
                guard !message.isDeleted else { throw APIError.unexpectedResponse }
                return {
                    performOpenChat(chat)
                    performOpenMessageTarget(message, in: chat)
                }
            }
        case .person(let uid):
            closeSidebarSearch()
            openProfile(.init(uid: uid))
        case .createGroup:
            setFeature(.createGroup, isCurrent: isCurrent, onPresent: closeSidebarSearch)
        case .joinGroup:
            setFeature(.joinGroup(""), isCurrent: isCurrent, onPresent: closeSidebarSearch)
        }
    }

    private func resolveSidebarSearchRoute(
        isCurrent: @escaping () -> Bool, unavailable: String.LocalizationValue,
        _ resolve: () async throws -> () -> Void
    ) async {
        do {
            let navigate = try await resolve()
            try Task.checkCancellation()
            guard isCurrent() else { return }
            requestNavigation(isCurrent: isCurrent, navigate)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            navigationError = AppLanguage.localized(unavailable)
        }
    }

    #if os(macOS)
        private var macSidebar: some View {
            MacArchiveSidebar(
                isArchived: isBrowsingArchived,
                allowsInteractiveBack: !isBrowsingFriendRequests,
                isSearching: isSearchPresented,
                activeBadges: ConversationTabBadges(
                    summaries: chatStore.state.conversationUnreadSummaries,
                    archived: false, showThreadsInMessages: showThreadsInMessages,
                    showUnreadMessageCount: chatStore.currentUserProfile?.showUnreadMessageCount
                        ?? false),
                archivedBadges: ConversationTabBadges(
                    summaries: chatStore.state.conversationUnreadSummaries,
                    archived: true, showThreadsInMessages: showThreadsInMessages,
                    showUnreadMessageCount: chatStore.currentUserProfile?.showUnreadMessageCount
                        ?? false),
                badgeColor: unreadBadgeColor,
                selection: scopeBinding(archived: isBrowsingArchived),
                onBack: closeArchived,
                account: { accountButton },
                actions: { conversationSearchButton },
                list: { archived in
                    chatList(
                        archived: archived,
                        active: archived == isBrowsingArchived && !isBrowsingFriendRequests)
                },
                search: { sidebarSearchContent })
        }

    #endif

    private func openArchived() {
        guard listPath.isEmpty else { return }
        requestNavigation {
            archivedScope = selectedScope
            listPath.append(.archive)
        }
    }

    private func closeArchived() {
        #if os(macOS)
            guard isBrowsingArchived, !isBrowsingFriendRequests else { return }
            requestNavigation { listPath.removeAll() }
        #else
            listPath.removeAll()
        #endif
    }

    private func openFriendRequests() {
        guard !isBrowsingFriendRequests else { return }
        requestNavigation { listPath.append(.friendRequests(.list)) }
    }

    @ViewBuilder
    private func friendRequestDestination(_ route: FriendRequestRoute) -> some View {
        Group {
            switch route {
            case .list:
                #if os(macOS)
                    VStack(spacing: 0) {
                        MacConversationListHeader {
                            CircularHeaderButton(systemImage: "chevron.backward") {
                                listPath.removeLast()
                            }
                            .accessibilityLabel("Back to chats")
                            Spacer(minLength: 0)
                            accountButton
                        }
                        .padding(.bottom, 6)
                        Text("Friend Requests")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                        FriendRequestsView(
                            currentUserID: me.uid, store: chatStore,
                            onOpenRequest: openFriendRequest)
                    }
                    .navigationTitle("")
                    .navigationBarBackButtonHidden(true)
                #else
                    FriendRequestsView(
                        currentUserID: me.uid, store: chatStore,
                        onOpenRequest: openFriendRequest)
                #endif
            case .profile(let context):
                UserProfileView(
                    uid: context.peerUID, currentUserID: me.uid, store: chatStore,
                    requestContext: context, onOpenChat: openChat)
            }
        }
        .environment(\.chatHeaderInset, 0)
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
        #endif
    }

    @ViewBuilder private var detailContent: some View {
        if let navigation = messageNavigation,
            navigation.conversation == selectedConversationID
        {
            if let chat = navigation.chat {
                ChatDetailPresentation(
                    chat: chat, currentUserID: me.uid, store: chatStore,
                    navigationTitle: selectedTitle,
                    threadID: navigation.conversation.threadID,
                    initialPosition: .message(navigation.messageID),
                    onOpenThread: isSigningOut ? nil : { openThread($0, in: chat) }
                )
                .id(navigation.id)
            } else if navigation.failed {
                ChahuaRecoverableErrorView(
                    title: "Couldn’t open notification",
                    message: "Check your connection and try again.",
                    retryTitle: "Try again",
                    onRetry: retryNotification
                )
                .voicePlaybackHeader(floating: true)
            } else {
                ChahuaLoadingView(title: "Loading conversation")
                    .voicePlaybackHeader(floating: true)
            }
        } else if let conversation = selectedConversation {
            detailView(conversation)
        } else {
            ChahuaEmptyStateView(
                title: "Select a conversation",
                message: "Choose a chat from the list to start reading.",
                systemImage: "bubble.left.and.bubble.right"
            )
            .frame(maxHeight: .infinity)
            .voicePlaybackHeader(floating: true)
        }
    }

    @ViewBuilder private func detailView(_ conversation: ConversationListItem) -> some View {
        switch conversation {
        case .chat(let chat):
            ChatDetailPresentation(
                chat: chat, currentUserID: me.uid, store: chatStore,
                onOpenThread: isSigningOut ? nil : { openThread($0, in: chat) }
            )
            .id(conversation.id)
        case .thread(let thread):
            ThreadDetailView(thread: thread, currentUserID: me.uid, store: chatStore)
                .id(conversation.id)
        }
    }

    @ViewBuilder private func threadDestination(_ key: ConversationKey) -> some View {
        if let thread = openedThread, thread.key == key {
            ChatDetailPresentation(
                chat: thread.chat, currentUserID: me.uid, store: chatStore,
                navigationTitle: threadTitle(thread), threadID: thread.rootID,
                initialPosition: thread.initialMessageID.map(TimelineInitialPosition.message)
                    ?? .liveEdge
            )
            .id(thread.id)
        }
    }

    private func openThread(_ message: MessageResponse, in chat: ChatListItem) {
        guard !isSigningOut, !message.isDeleted || message.threadInfo != nil,
            message.chatId == chat.id
        else { return }
        pushThread(threadNavigation(for: message, in: currentChatForRouting(chat)))
    }

    private func openDiscussion(_ chat: ChatListItem, _ id: MessageID, _ preview: MessagePreview?) {
        guard !isSigningOut else { return }
        pushThread(
            ThreadNavigation(
                chat: currentChatForRouting(chat), rootID: id.description,
                title: preview.map(messagePreview) ?? AppLanguage.localized("Thread"),
                preview: preview))
    }

    private func updateOpenedThread(_ change: ConversationChange) {
        guard var thread = openedThread, let id = MessageID(thread.rootID) else { return }
        switch change {
        case .realtime(let event):
            guard event.conversationChatID == thread.chat.id else { return }
            switch event {
            case .message(let root), .messageUpdated(let root), .messageDeleted(let root):
                guard root.id == id, root.replyRootId == nil else { return }
                thread.root =
                    chatStore.conversationMessages.deletedMessageIDs(chatID: thread.chat.id)
                        .contains(id)
                    ? root.redactedForDeletion() : root
                thread.preview = thread.root?.replyPreview
            case .messagesBulkDeleted(let payload) where payload.messageIds.contains(id):
                thread.root = thread.root?.redactedForDeletion()
                thread.preview = (thread.preview ?? thread.root?.replyPreview)?
                    .redactedForDeletion()
            default: return
            }
        case .syncHistoryInvalidated(let chatID, _) where chatID == thread.chat.id:
            thread.root = nil
            thread.preview = nil
        default: return
        }
        thread.title = thread.preview.map(messagePreview) ?? AppLanguage.localized("Thread")
        openedThread = thread
    }

    private func threadNavigation(for root: MessageResponse, in chat: ChatListItem)
        -> ThreadNavigation
    {
        let preview = messagePreview(root.replyPreview)
        return ThreadNavigation(
            chat: chat, rootID: root.id.description,
            title: preview.isEmpty ? AppLanguage.localized("Thread") : preview,
            root: root)
    }

    private func currentChatForRouting(_ chat: ChatListItem) -> ChatListItem {
        // Equality-filtered detail routes need not refresh their captured unread
        // row on every publication. Navigation commands resolve it when invoked.
        chatStore.state.chats.first { $0.id == chat.id }
            ?? chatStore.state.archivedChats.first { $0.id == chat.id } ?? chat
    }

    private func requestNavigation(
        leavesFeature: Bool = true, leavesGroup: Bool = true, leavesMessageEdit: Bool = true,
        isCurrent: @escaping () -> Bool = { true },
        onCancel: (() -> Void)? = nil, _ action: @escaping () -> Void
    ) {
        let uid = me.uid
        let revision = chatStore.sessionRevision
        let execute = {
            guard chatStore.currentUserProfile?.uid == uid,
                chatStore.sessionRevision == revision, isCurrent()
            else { return }
            if leavesFeature {
                featureExitGuard.invalidate()
                feature = nil
            }
            if leavesGroup {
                groupExitGuard.invalidate()
                showsInspector = false
            }
            action()
        }
        let leaveMessageEdit = {
            if leavesMessageEdit {
                messageEditExitCoordinator.requestExit(execute, onCancel: onCancel)
            } else {
                execute()
            }
        }
        let leaveGroup = {
            if leavesGroup {
                groupExitGuard.requestExit(leaveMessageEdit, onCancel: onCancel)
            } else {
                leaveMessageEdit()
            }
        }
        if leavesFeature {
            featureExitGuard.requestExit(leaveGroup, onCancel: onCancel)
        } else {
            leaveGroup()
        }
    }

    private func invalidateFormGuards() {
        featureExitGuard.invalidate()
        groupExitGuard.invalidate()
        messageEditExitCoordinator.invalidate()
    }

    private var inspectorPresentation: Binding<Bool> {
        Binding(get: { showsInspector }, set: setInspectorPresented)
    }

    private func setInspectorPresented(_ presented: Bool) {
        if presented { showsMessageSearch = false }
        let apply = {
            #if os(macOS)
                UserDefaults.standard.set(presented, forKey: inspectorPreferenceKey)
            #endif
            withAnimation(.easeInOut(duration: 0.2)) { showsInspector = presented }
        }
        if presented {
            apply()
        } else {
            requestNavigation(leavesFeature: false, leavesMessageEdit: false, apply)
        }
    }

    private var sidePanelPresentation: Binding<Bool> {
        Binding(
            get: { showsInspector || showsMessageSearch },
            set: { presented in
                if showsMessageSearch {
                    showsMessageSearch = presented
                } else {
                    setInspectorPresented(presented)
                }
            })
    }

    @ViewBuilder
    private var sidePanelContent: some View {
        #if os(macOS)
            if showsMessageSearch, let session = messageSearch {
                MessageSearchView(
                    model: session.model, onSelect: openSearchResult,
                    onClose: { showsMessageSearch = false }, isPanel: true)
            } else {
                inspectorContent
            }
        #else
            inspectorContent
        #endif
    }

    private func setFeature(
        _ destination: FeatureDestination?, isCurrent: @escaping () -> Bool = { true },
        onPresent: (() -> Void)? = nil
    ) {
        let removesGroupForm: Bool
        switch destination {
        case .createGroup?, .joinGroup?: removesGroupForm = true
        default: removesGroupForm = false
        }
        requestNavigation(
            leavesGroup: removesGroupForm,
            leavesMessageEdit: removesGroupForm, isCurrent: isCurrent
        ) {
            if removesGroupForm {
                showsInspector = false
                removeGroupDestinations()
            }
            profilePath.removeAll()
            nestedProfile = nil
            onPresent?()
            feature = destination
        }
    }

    private func completeGroupForm(_ chat: ChatListItem) {
        // The form has already committed and cleared its own protection.
        featureExitGuard.invalidate()
        performOpenChat(chat)
    }

    private func pushThread(_ thread: ThreadNavigation) {
        requestNavigation { performPushThread(thread) }
    }

    private func performPushThread(_ thread: ThreadNavigation) {
        openedThread = thread
        #if os(macOS)
            withAnimation(nil) { detailRoutes = [.thread(thread.key)] }
        #else
            withAnimation { detailRoutes = [.thread(thread.key)] }
        #endif
    }

    private func popThread() {
        requestNavigation { performPopThread() }
    }

    private func performPopThread() {
        #if os(macOS)
            withAnimation(nil) { detailRoutes.removeAll() }
        #else
            withAnimation { detailRoutes.removeAll() }
        #endif
    }

    private var infoAction: (() -> Void)? {
        if let key = headerThreadKey, threadInfoAction?.conversation == key {
            return threadInfoAction?.perform
        }
        guard threadPath.isEmpty, let chat = selectedInfoChat else { return nil }
        return {
            guard groupPath.isEmpty, !isSigningOut else { return }
            withAnimation {
                if UserProfilePresentation.usesModal {
                    setInspectorPresented(!showsInspector)
                } else {
                    detailRoutes.append(.group(.info(chat)))
                }
            }
        }
    }

    private func updateHeaderNotifications(
        _ chat: ChatListItem, request: UpdateNotificationSettingRequest?
    ) async {
        guard !isUpdatingHeaderMute, !isSigningOut,
            chatStore.currentUserProfile?.uid == me.uid
        else { return }
        isUpdatingHeaderMute = true
        defer { isUpdatingHeaderMute = false }
        do {
            let resolved: UpdateNotificationSettingRequest
            if let request {
                resolved = request
            } else {
                try await chatStore.loadNotificationDefaults()
                guard let defaults = chatStore.state.notificationDefaults else {
                    throw APIError.unavailable
                }
                resolved = ChatNotificationState.unmute(chat, defaults: defaults)
            }
            guard !isSigningOut, chatStore.currentUserProfile?.uid == me.uid else { return }
            try await chatStore.setNotificationSetting(chatID: chat.id, request: resolved)
        } catch is CancellationError {
        } catch {
            navigationError = error.localizedDescription
        }
    }

    /// The selected group or DM, whose info page the header opens; threads have none.
    private var selectedInfoChat: ChatListItem? {
        guard selectedConversationID?.threadID == nil else { return nil }
        let chat: ChatListItem?
        if let navigationChat = messageNavigation?.chat {
            chat = navigationChat
        } else if case .chat(let selected) = selectedConversation {
            chat = selected
        } else {
            chat = nil
        }
        return chat
    }

    /// The chat searched from the visible conversation; threads search their parent chat.
    private var searchableChat: ChatListItem? {
        if let chat = messageNavigation?.chat { return chat }
        switch selectedConversation {
        case .chat(let chat):
            return chat
        case .thread(let thread):
            return chatStore.state.chats.first { $0.id == thread.chatId }
                ?? chatStore.state.archivedChats.first { $0.id == thread.chatId }
        case nil:
            return nil
        }
    }

    private var searchAction: (() -> Void)? {
        guard let chat = searchableChat else { return nil }
        return { openMessageSearch(in: chat) }
    }

    private func openMessageSearch(in chat: ChatListItem) {
        requestNavigation(leavesMessageEdit: false) { performOpenMessageSearch(in: chat) }
    }

    private func performOpenMessageSearch(in chat: ChatListItem) {
        guard !isSigningOut else { return }
        showsInspector = false
        if messageSearch?.chat.id != chat.id {
            let store = chatStore
            let chatID = chat.id
            messageSearch = MessageSearchSession(
                chat: chat,
                model: MessageSearchModel(chatID: chatID) { query in
                    try await store.searchMessages(chatID: chatID, query: query)
                })
        }
        #if os(macOS)
            withAnimation(.easeInOut(duration: 0.2)) { showsMessageSearch.toggle() }
        #else
            guard groupPath.last != .search(chat) else { return }
            withAnimation { detailRoutes.append(.group(.search(chat))) }
        #endif
    }

    /// Leaves the retained search page and opens the result in its chat or thread.
    private func openSearchResult(_ message: MessageResponse) {
        guard let chat = messageSearch?.chat else { return }
        openMessageTarget(message, in: chat)
    }

    private func openMessageTarget(_ message: MessageResponse, in chat: ChatListItem) {
        requestNavigation { performOpenMessageTarget(message, in: chat) }
    }

    private func performOpenMessageTarget(_ message: MessageResponse, in chat: ChatListItem) {
        guard !isSigningOut, message.chatId == chat.id else { return }
        showsInspector = false
        let chatKey = ConversationKey(chatID: chat.id, threadID: nil)
        guard let rootID = message.replyRootId else {
            detailRoutes.removeAll()
            openedThread = nil
            messageNavigation = MessageNavigation(searchResult: message, in: chat, userID: me.uid)
            selectedConversationID = chatKey
            return
        }
        // Keep the parent chat underneath, so Back leaves the thread for its chat.
        if selectedConversationID != chatKey {
            if messageNavigation?.conversation != chatKey { messageNavigation = nil }
            selectedConversationID = chatKey
        }
        let subscribedRoot = (chatStore.state.threads + chatStore.state.archivedThreads).first {
            $0.chatId == chat.id && $0.threadRootMessage.id.description == rootID
        }
        let preview = subscribedRoot.map { messagePreview($0.threadRootMessage) }
        performPushThread(
            ThreadNavigation(
                chat: chat, rootID: rootID,
                title: preview.flatMap { $0.isEmpty ? nil : $0 } ?? AppLanguage.localized("Thread"),
                initialMessageID: message.id))
    }

    @ViewBuilder
    private func groupDestination(_ route: GroupRoute) -> some View {
        Group {
            switch route {
            case .info(let chat):
                GroupInfoView(
                    chat: chat, currentUserID: me.uid, store: chatStore,
                    exitGuard: groupExitGuard,
                    onLeave: {
                        if selectedConversationID?.chatID == chat.id {
                            invalidateFormGuards()
                            performSelectConversation(nil)
                        }
                    },
                    onSearch: { openMessageSearch(in: chat) },
                    onOpenMessage: { detailRoutes.append(.group(.source(chat, $0))) },
                    onOpenThread: { detailRoutes.append(.group(.thread(chat, $0))) },
                    justCreated: newlyCreatedGroupID == chat.id
                )
                .id(chat.id)
                .formDiscardConfirmation(groupExitGuard)
            case .search(let chat):
                if let session = messageSearch, session.chat.id == chat.id {
                    MessageSearchView(model: session.model, onSelect: openSearchResult)
                        .voicePlaybackHeader()
                }
            case .source(let chat, let message):
                ChatDetailPresentation(
                    chat: chat, currentUserID: me.uid, store: chatStore,
                    threadID: message.replyRootId, initialPosition: .message(message.id),
                    onOpenThread: isSigningOut
                        ? nil
                        : { detailRoutes.append(.group(.thread(currentChatForRouting(chat), $0))) })
            case .thread(let chat, let root):
                ChatDetailPresentation(
                    chat: chat, currentUserID: me.uid, store: chatStore,
                    navigationTitle: AppLanguage.localized("Thread"),
                    threadID: root.id.description, initialPosition: .liveEdge,
                    onOpenThread: isSigningOut
                        ? nil
                        : { detailRoutes.append(.group(.thread(currentChatForRouting(chat), $0))) })
            }
        }
        // Native destinations must not inherit the timeline's floating-header inset.
        .environment(\.chatHeaderInset, 0)
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
        #endif
    }

    private var conversationSearchButton: some View {
        ConversationListSearchButton(action: presentSidebarSearch)
            .disabled(isSigningOut)
    }

    private var accountButton: some View {
        Button {
            setSettingsPresented(true)
        } label: {
            accountAvatar
                .frame(width: CircularHeaderIcon.diameter, height: CircularHeaderIcon.diameter)
                .contentShape(Circle())
                .modifier(ChatGlassSurface(shape: Circle(), isInteractive: true))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
    }

    @ViewBuilder
    private var accountAvatar: some View {
        let avatar = AvatarView(
            url: me.avatarUrl.flatMap(URL.init(string:)),
            displayName: me.username,
            diameter: accountAvatarDiameter
        )
        .accessibilityLabel("Settings")
        #if os(iOS)
            if usesAccountHero {
                avatar.modifier(AccountAvatarEndpoint(role: .source))
            } else {
                avatar
            }
        #else
            avatar
        #endif
    }

    @ViewBuilder
    private func featureDestination(_ destination: FeatureDestination) -> some View {
        switch destination {
        case .createGroup:
            CreateGroupView(
                store: chatStore, exitGuard: featureExitGuard, onCancel: { setFeature(nil) },
                onOpenChat: { chat in
                    completeGroupForm(chat)
                    newlyCreatedGroupID = chat.id
                })
        case .joinGroup(let code):
            JoinGroupView(
                store: chatStore, exitGuard: featureExitGuard, initialCode: code,
                onOpenChat: completeGroupForm)
        case .profile(let route):
            UserProfileView(
                uid: route.uid, currentUserID: me.uid, store: chatStore,
                onClose: { setFeature(nil) }, sourceGroupID: route.groupID, onOpenChat: openChat)
        case .requestProfile(let context):
            UserProfileView(
                uid: context.peerUID, currentUserID: me.uid, store: chatStore,
                onClose: { setFeature(nil) }, requestContext: context, onOpenChat: openChat)
        }
    }

    private func openFriendRequest(_ context: FriendRequestProfileContext) {
        if UserProfilePresentation.usesModal {
            setFeature(.requestProfile(context))
        } else {
            listPath.append(.friendRequests(.profile(context)))
        }
    }

    private func openProfile(_ route: UserProfileRoute) {
        if feature == nil {
            feature = .profile(route)
        } else if UserProfilePresentation.usesModal {
            if feature != .profile(route) { nestedProfile = route }
        } else if feature == .profile(route) {
            profilePath.removeAll()
        } else if let index = profilePath.firstIndex(of: route) {
            profilePath.removeSubrange(profilePath.index(after: index)...)
        } else {
            profilePath.append(route)
        }
    }

    private func openChat(_ chat: ChatListItem) {
        requestNavigation { performOpenChat(chat) }
    }

    private func performOpenChat(_ chat: ChatListItem) {
        closeSidebarSearch()
        showsInspector = false
        chatStore.retainChatForNavigation(chat)
        feature = nil
        profilePath.removeAll()
        nestedProfile = nil
        inspectorProfile = nil
        showsSettings = false
        let conversation = ConversationKey(chatID: chat.id, threadID: nil)
        if selectedConversationID == conversation {
            // Pop back to the existing main timeline, including its message anchor,
            // view identity and composer, rather than selecting it again.
            if isBrowsingFriendRequests {
                listPath = isBrowsingArchived ? [.archive] : []
            }
            detailRoutes.removeAll()
            openedThread = nil
            return
        }

        // A different chat (or a standalone thread's parent) belongs above its
        // own list, not above a stale friend-request/profile sidebar stack.
        let isArchived = chat.archived
        if isArchived {
            if !isBrowsingArchived { archivedScope = selectedScope }
            listPath = [.archive]
        } else {
            listPath.removeAll()
        }
        performSelectConversation(conversation)
    }

    private func openSourceMessage(_ message: MessageResponse, in chat: ChatListItem) {
        requestNavigation {
            feature = nil
            performOpenMessageTarget(message, in: chat)
        }
    }

    private struct FailedChatLink: Identifiable {
        let url: URL
        let canRetry: Bool
        var id: URL { url }
    }

    private func requestIncomingURL(_ url: URL) {
        failedLink = nil
        let revision = chatStore.sessionRevision
        requestNavigation(
            isCurrent: { pendingURL.wrappedValue == url },
            onCancel: {
                if pendingURL.wrappedValue == url { pendingURL.wrappedValue = nil }
            },
            {
                feature = nil
                showsInspector = false
                removeGroupDestinations()
                Task {
                    guard chatStore.sessionRevision == revision else { return }
                    await openIncomingURL(url)
                    if pendingURL.wrappedValue == url, chatStore.sessionRevision == revision {
                        pendingURL.wrappedValue = nil
                    }
                }
            }
        )
    }

    private func openIncomingURL(_ url: URL) async {
        let revision = chatStore.sessionRevision
        let origin = AppConfiguration.applicationURL
        guard url.scheme == origin.scheme, url.host == origin.host, url.port == origin.port else {
            navigationError = AppLanguage.localized("This link belongs to a different server.")
            return
        }
        let isCurrent = {
            pendingURL.wrappedValue == url && chatStore.sessionRevision == revision
                && chatStore.currentUserProfile?.uid == me.uid && !isSigningOut && !Task.isCancelled
        }
        do {
            if let link = MessagePermalink(url: url) {
                let (message, chat) = try await chatStore.resolveMessageLink(
                    chatID: link.chatID, messageID: link.messageID)
                guard isCurrent() else { return }
                guard !message.isDeleted else {
                    failedLink = .init(url: url, canRetry: false)
                    return
                }
                performOpenChat(chat)
                performOpenMessageTarget(message, in: chat)
            } else if let link = ChatPermalink(url: url) {
                if let rootID = link.threadID {
                    let (root, chat) = try await chatStore.resolveMessageLink(
                        chatID: link.chatID, messageID: rootID)
                    guard isCurrent() else { return }
                    guard !root.isDeleted, root.replyRootId == nil else {
                        failedLink = .init(url: url, canRetry: false)
                        return
                    }
                    performOpenChat(chat)
                    performPushThread(threadNavigation(for: root, in: chat))
                } else {
                    let chat = try await chatStore.socialChat(id: link.chatID)
                    guard isCurrent() else { return }
                    performOpenChat(chat)
                }
            } else if url.path.hasPrefix("/chats/join/"),
                let code = GroupInviteLink.code(from: url.absoluteString)
            {
                feature = .joinGroup(code)
            } else {
                navigationError = AppLanguage.localized("This link is not supported.")
            }
        } catch is CancellationError {
        } catch {
            guard isCurrent() else { return }
            switch error {
            case APIError.http(403, _), APIError.http(404, _):
                failedLink = .init(url: url, canRetry: false)
            default:
                failedLink = .init(url: url, canRetry: true)
            }
        }
    }

    private func openVoiceSource(
        _ source: MessageResponse, onAccepted: @escaping () -> Void, onUnavailable: () -> Void
    ) async {
        guard !isSigningOut else { return }
        let revision = chatStore.sessionRevision
        do {
            let (message, chat) = try await chatStore.resolveMessageLink(
                chatID: source.chatId, messageID: source.id)
            try Task.checkCancellation()
            guard !message.isDeleted else {
                onUnavailable()
                return
            }
            requestNavigation(
                isCurrent: { chatStore.sessionRevision == revision && !isSigningOut },
                {
                    onAccepted()
                    showsSettings = false
                    nestedProfile = nil
                    inspectorProfile = nil
                    closeSidebarSearch()
                    if isBrowsingFriendRequests { listPath.removeAll() }
                    performOpenMessageTarget(message, in: chat)
                })
        } catch is CancellationError {
        } catch {
            if chatStore.sessionRevision == revision { onUnavailable() }
        }
    }

    private var settings: some View {
        NotificationSettingsView(
            notifications: notifications, chatStore: chatStore,
            me: me, isSigningOut: isSigningOut,
            onSignOut: onSignOut, onOpenChat: openChat,
            onOpenSource: { message, chat in
                showsSettings = false
                openSourceMessage(message, in: chat)
            },
            usesHeroLayout: usesAccountHero,
            onClose: usesAccountHero ? { setSettingsPresented(false) } : nil
        )
        #if os(macOS)
            .modifier(TimelineInteractionOverlayRoot())
        #endif
    }

    private func setSettingsPresented(_ presented: Bool) {
        showsSettings = presented
    }

    private var usesAccountHero: Bool {
        #if os(iOS)
            UIDevice.current.userInterfaceIdiom == .phone
        #else
            false
        #endif
    }

    #if os(macOS)
        private var windowTitle: String {
            let app =
                Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? "Chahua"
            guard displayValues.showChatWindowTitle, !isSigningOut else { return app }
            let name = searchableChat?.chatDisplayName ?? openedThread?.chat.chatDisplayName
            guard let name, !name.isEmpty else { return app }
            let prefix = headerThreadKey == nil ? "" : AppLanguage.localized("Thread") + " · "
            return prefix + name + " · " + app
        }
    #endif

    private func threadTitle(_ thread: ThreadNavigation) -> String {
        if thread.chat.kind == .group, displayValues.hideBlockedGroupMessages {
            let hidden: Bool
            if let root = thread.root {
                hidden = displayValues.hidesGroupMessage(root)
            } else if let preview = thread.preview {
                hidden = displayValues.hidesGroupPreview(preview)
            } else {
                let matches: (ThreadListItem) -> Bool = { $0.conversationKey == thread.key }
                let listed =
                    chatStore.state.threads.first(where: matches)
                    ?? chatStore.state.archivedThreads.first(where: matches)
                hidden =
                    listed.map { displayValues.hidesGroupPreview($0.threadRootMessage) } ?? true
            }
            if hidden { return AppLanguage.localized("[Blocked message]") }
        }
        return thread.title
    }

    private var selectedTitle: String {
        if case .thread(let thread) = selectedConversation, thread.chatKind == .group,
            displayValues.hidesGroupPreview(thread.threadRootMessage)
        {
            return AppLanguage.localized("[Blocked message]")
        }
        if let navigation = messageNavigation {
            if navigation.conversation.threadID != nil {
                return selectedConversation?.title ?? AppLanguage.localized("Thread")
            }
            return navigation.chat?.chatDisplayName ?? AppLanguage.localized("Loading conversation")
        }
        return selectedConversation?.title ?? ""
    }

    /// The thread whose title bar is visible, opened from a timeline, the thread
    /// list, a notification, or search; `nil` while a chat is visible.
    private var headerThreadKey: ConversationKey? {
        if let key = threadPath.last { return key }
        return selectedConversationID?.threadID == nil ? nil : selectedConversationID
    }

    private var threadParentTitle: String? {
        guard let key = headerThreadKey else { return nil }
        if let parent = chatStore.chat(id: key.chatID) { return parent.chatDisplayName }
        if let openedThread, openedThread.key == key { return openedThread.chat.chatDisplayName }
        if let chat = messageNavigation?.chat, chat.id == key.chatID { return chat.chatDisplayName }
        if case .thread(let thread) = selectedConversation { return thread.chatName }
        return nil
    }

    /// Threads keep their composite identity beside the title, separate from subscription controls.
    private func headerLeading(for key: ConversationKey?) -> ThreadHeaderAvatar? {
        guard let key, key.threadID != nil else { return nil }
        let parent =
            chatStore.state.chats.first { $0.id == key.chatID }
            ?? chatStore.state.archivedChats.first { $0.id == key.chatID }
            ?? (openedThread?.key == key ? openedThread?.chat : nil)
            ?? (messageNavigation?.chat?.id == key.chatID ? messageNavigation?.chat : nil)
        return ThreadHeaderAvatar(
            key: key, parent: parent, store: chatStore,
            diameter: ChatFloatingHeader<EmptyView>.avatarDiameter,
            root: openedThread?.key == key ? openedThread?.root : nil)
    }

    /// Threads show their subscription control where chats show their avatar.
    @ViewBuilder private func headerTrailing(for key: ConversationKey?) -> some View {
        if let key, key.threadID != nil, let model = threadSubscription, model.key == key {
            ThreadSubscriptionMenu(model: model)
        } else {
            selectedAvatar
        }
    }

    @ViewBuilder private var selectedAvatar: some View {
        if let conversation = selectedConversation {
            ConversationAvatarView(
                item: conversation, store: chatStore,
                diameter: ChatFloatingHeader<EmptyView>.avatarDiameter)
        } else if let chat = messageNavigation?.chat {
            ChatPresenceContent(presence: chatStore.presence) { presence in
                AvatarView(
                    url: chat.chatAvatarURL, displayName: chat.chatDisplayName,
                    diameter: ChatFloatingHeader<EmptyView>.avatarDiameter,
                    isOnline: ChatPresenceDisplay.isOnline(chat, in: presence))
            }
        }
    }

    /// Server-authoritative Main badge, excluding this route's parent chat.
    private var backBadgeCount: Int {
        chatStore.backBadgeCount(excludingChatID: backBadgeChatID)
    }

    private var backBadgeChatID: String? {
        threadPath.last?.chatID
            ?? messageNavigation?.conversation.chatID
            ?? selectedConversationID?.chatID
    }

    private var headerNotificationChat: ChatListItem? {
        guard threadPath.isEmpty, let chat = selectedInfoChat else { return nil }
        return chatStore.notificationChatSnapshot(chat)
    }

    /// Covers such as search, records, or settings do not replace the read scope.
    private var readScopeSelection: ConversationKey? {
        for route in detailRoutes.reversed() {
            switch route {
            case .thread(let key):
                return key
            case .group(.thread(let chat, let root)):
                return .init(chatID: chat.id, threadID: root.id.description)
            case .group(.source(let chat, let message)),
                .destination(.message(let chat, let message)):
                return .init(chatID: chat.id, threadID: message.replyRootId)
            case .destination(.conversation(let chat)):
                return .init(chatID: chat.id)
            case .group(.info), .group(.search), .destination(.records):
                continue
            }
        }
        return selectedConversationID
    }

    private var visibleConversation: ConversationKey? {
        guard isVisible, scenePhase == .active, !showsSettings,
            !isSigningOut, groupPath.isEmpty
        else { return nil }
        if let key = threadPath.last { return key }
        if let navigation = messageNavigation {
            return navigation.chat == nil ? nil : navigation.conversation
        }
        return selectedConversation?.id
    }

    private func reportVisibleConversation() {
        notifications.setVisibleConversation(
            sceneID: notificationSceneID, conversation: visibleConversation)
    }

    private func claimNotification() {
        guard scenePhase == .active, !isSigningOut,
            let route = notifications.pendingNavigation,
            !declinedNotificationIDs.contains(route.id)
        else { return }
        requestNavigation(
            isCurrent: { notifications.pendingNavigation?.id == route.id },
            onCancel: { declinedNotificationIDs.insert(route.id) },
            {
                guard notifications.pendingNavigation?.id == route.id,
                    notifications.takeNavigation()?.id == route.id
                else { return }
                performClaimNotification(route)
            }
        )
    }

    private func performClaimNotification(_ route: PushNotificationRoute) {
        feature = nil
        showsInspector = false
        // Taking is synchronous across windows; keep the route while the
        // separate metadata task runs, including across cancellation/retry.
        detailRoutes.removeAll()
        openedThread = nil
        listPath.removeAll()
        messageNavigation = MessageNavigation(notification: route, userID: me.uid)
        showsSettings = false
        retainMessageSearch(forChatID: route.chatID)
        selectedConversationID = route.conversation
    }

    private func selectConversation(_ conversation: ConversationKey?) {
        guard
            conversation != selectedConversationID || !detailRoutes.isEmpty
                || messageNavigation != nil
        else { return }
        requestNavigation(
            leavesMessageEdit: conversation != (threadPath.last ?? selectedConversationID)
                || messageNavigation != nil || !detailRoutes.isEmpty
        ) { performSelectConversation(conversation) }
    }

    private func performSelectConversation(_ conversation: ConversationKey?) {
        newlyCreatedGroupID = nil
        feature = nil
        let returningToTimeline = detailNavigation.select(conversation)
        openedThread = nil
        if !returningToTimeline { messageNavigation = nil }
        retainMessageSearch(forChatID: conversation?.chatID)
    }

    /// Search results survive only while their chat (or one of its threads) stays selected.
    private func retainMessageSearch(forChatID chatID: String?) {
        if messageSearch?.chat.id != chatID {
            messageSearch = nil
            showsMessageSearch = false
        }
    }

    private func retryNotification() {
        guard messageNavigation?.userID == me.uid, !isSigningOut else { return }
        messageNavigation?.failed = false
        messageNavigation?.requestID = UUID()
    }

    private func resolveNotification() async {
        guard let navigation = messageNavigation,
            let route = navigation.notificationRoute,
            navigation.userID == me.uid, !isSigningOut,
            navigation.chat == nil
        else { return }
        do {
            let chat = try await chatStore.chatForNotification(route)
            try Task.checkCancellation()
            guard messageNavigation?.requestID == navigation.requestID else { return }
            messageNavigation?.chat = chat
        } catch is CancellationError {
            // Keep the claimed route so a reappearing shell can resume loading.
        } catch {
            guard !Task.isCancelled,
                messageNavigation?.requestID == navigation.requestID
            else { return }
            messageNavigation?.failed = true
        }
    }

    private var accountAvatarDiameter: CGFloat {
        #if os(macOS)
            26
        #else
            32
        #endif
    }

    private var chatHeaderHorizontalInset: CGFloat {
        #if os(macOS)
            16
        #else
            12
        #endif
    }

    private var selectedConversation: ConversationListItem? {
        guard let selectedConversationID else { return nil }
        if let threadID = selectedConversationID.threadID {
            let matches: (ThreadListItem) -> Bool = {
                $0.chatId == selectedConversationID.chatID
                    && $0.threadRootMessage.id.description == threadID
            }
            return
                (chatStore.state.threads.first(where: matches)
                ?? chatStore.state.archivedThreads.first(where: matches)).map(
                    ConversationListItem.thread)
        }
        return
            (chatStore.state.chats.first { $0.id == selectedConversationID.chatID }
            ?? chatStore.state.archivedChats.first { $0.id == selectedConversationID.chatID }).map(
                ConversationListItem.chat)
    }

}

private struct FeatureModalSizing: ViewModifier {
    let isCreation: Bool
    let isProfile: Bool
    func body(content: Content) -> some View {
        if isCreation {
            content
        } else if isProfile && UserProfilePresentation.usesModal {
            content.modifier(ProfileModalSizing())
        } else {
            content.frame(minWidth: 320, minHeight: 420)
        }
    }
}
