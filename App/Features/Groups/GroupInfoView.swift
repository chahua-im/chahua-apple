import ChahuaAPI
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct GroupInfoView: View {
    let chat: ChatListItem
    let currentUserID: Int32
    @ObservedObject private var store: ChatStore
    @ObservedObject private var exitGuard: FormExitGuard
    let onLeave: () -> Void
    let onSearch: () -> Void
    let onOpenMessage: (MessageResponse) -> Void
    let onOpenThread: (MessageResponse) -> Void
    let isInspector: Bool
    let onClose: (() -> Void)?

    @State private var groupInfo: GroupInfoResponse?
    @State private var isUpdatingNotifications = false
    @State private var isLoadingInfo = false
    @State private var isLeaving = false
    @State private var safetyConfirmation: GroupInfoSafetyAction?
    @State private var relationship: FriendRelationshipResponse?
    @State private var isLoadingRelationship = false
    @State private var isChangingRelationship = false
    @State private var failure: GroupInfoFailure?
    @State private var infoRevision = 0
    @State private var showsManagement = false
    @State private var showsFirstInvitation = false
    @State private var invitationOwner = UUID()
    @State private var showCreationNotice: Bool
    @Environment(\.imageDetailPresenter) private var imagePresenter
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openUserProfile) private var openUserProfile
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @AppStorage(AppLanguage.storageKey) private var languageRawValue = AppLanguage.system.rawValue
    @State private var sessionRevision: Int

    init(
        chat: ChatListItem,
        currentUserID: Int32,
        store: ChatStore,
        exitGuard: FormExitGuard,
        onLeave: @escaping () -> Void,
        onSearch: @escaping () -> Void,
        onOpenMessage: @escaping (MessageResponse) -> Void = { _ in },
        onOpenThread: @escaping (MessageResponse) -> Void = { _ in },
        isInspector: Bool = false,
        onClose: (() -> Void)? = nil,
        justCreated: Bool = false
    ) {
        self.chat = chat
        self.currentUserID = currentUserID
        self.store = store
        self.exitGuard = exitGuard
        self.onLeave = onLeave
        self.onSearch = onSearch
        self.onOpenMessage = onOpenMessage
        self.onOpenThread = onOpenThread
        self.isInspector = isInspector
        self.onClose = onClose
        _showCreationNotice = State(initialValue: justCreated)
        _sessionRevision = State(initialValue: store.sessionRevision)
    }

    private var usesDesignedPresentation: Bool {
        #if os(macOS)
            true
        #else
            isInspector || horizontalSizeClass == .regular
        #endif
    }

    private var usesContentHeader: Bool {
        isInspector || (usesDesignedPresentation && onClose != nil)
    }

    private var isDense: Bool {
        #if os(macOS)
            true
        #else
            false
        #endif
    }

    private var pageBackground: Color {
        usesDesignedPresentation && colorScheme == .light
            ? Color(red: 0.965, green: 0.965, blue: 0.975)
            : ChahuaTheme.conversationBackground(for: colorScheme)
    }

    private var cardBackground: Color {
        usesDesignedPresentation && colorScheme == .light
            ? .white : ChahuaTheme.ChatBubble.incomingBackground(for: colorScheme)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: usesDesignedPresentation ? (isDense ? 10 : 12) : 20) {
                hero
                if showCreationNotice, !isDM, isCurrentSession, groupInfo?.myRole == .admin {
                    creationNotice
                }
                if isDM { actions }
                if let description {
                    descriptionCard(description)
                }
                if isLoadingInfo, groupInfo == nil {
                    ProgressView()
                        .controlSize(.small)
                } else if failure?.operation.isLoad == true {
                    HStack {
                        Text("Couldn’t load group info")
                            .foregroundStyle(.secondary)
                        Button("Retry") { retry(.load) }
                    }
                    .font(.footnote)
                }
                if isDM, relationship?.isFriend == true, let peer = groupInfo?.peer ?? chat.peer {
                    NavigationLink {
                        FriendPrivacySettingsView(store: store, peerUID: peer.uid)
                            .id(peer.uid)
                            .modifier(GroupPanelNavigation(title: "Privacy Settings"))
                            .voicePlaybackHeader()
                    } label: {
                        HStack {
                            Image(systemName: "hand.raised.fill")
                                .font(
                                    .system(
                                        size: usesDesignedPresentation ? 12 : 16, weight: .medium)
                                )
                                .foregroundStyle(.white)
                                .frame(
                                    width: usesDesignedPresentation ? 24 : 30,
                                    height: usesDesignedPresentation ? 24 : 30
                                )
                                .background(
                                    .blue, in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                            Text("Privacy Settings")
                                .font(usesDesignedPresentation ? .subheadline : .body)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, usesDesignedPresentation ? 12 : 16)
                        .padding(.vertical, usesDesignedPresentation ? (isDense ? 8 : 10) : 14)
                        .background(
                            cardBackground,
                            in: RoundedRectangle(cornerRadius: usesDesignedPresentation ? 10 : 18)
                        )
                        .contentShape(
                            RoundedRectangle(cornerRadius: usesDesignedPresentation ? 10 : 18))
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                }
                if !isDM { groupLinks }
                contentLinks
                if !isDM {
                    Button(role: .destructive) {
                        safetyConfirmation = .leaveGroup
                    } label: {
                        HStack {
                            Label("Leave group", systemImage: "rectangle.portrait.and.arrow.right")
                            Spacer()
                            if isLeaving { ProgressView().controlSize(.small) }
                        }
                        .foregroundStyle(.red)
                        .padding(14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isLeaving || isUpdatingNotifications || !isCurrentSession)
                    .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("leave-group-button")
                }
            }
            .frame(maxWidth: usesDesignedPresentation ? 520 : 760)
            .padding(.horizontal, usesDesignedPresentation ? (isDense ? 14 : 16) : 20)
            .padding(.top, usesDesignedPresentation ? 6 : 24)
            .padding(.bottom, usesDesignedPresentation ? 20 : 32)
            .frame(maxWidth: .infinity)
        }
        .background(pageBackground)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if usesContentHeader { inspectorHeader }
                VoicePlaybackHeaderRow()
            }
        }
        .navigationTitle(
            usesContentHeader ? LocalizedStringKey("") : (isDM ? "Chat Info" : "Group Info")
        )
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            // Pushed pages restore native navigation chrome and its Back button.
            .toolbar(usesContentHeader ? .hidden : .automatic, for: .navigationBar)
        #endif
        .modifier(GroupInfoRootNavigation(hidesModalToolbar: usesContentHeader))
        .navigationDestination(isPresented: $showsManagement) {
            GroupManagementView(
                chat: chat, currentUserID: currentUserID, store: store, exitGuard: exitGuard
            )
            .modifier(GroupPanelNavigation(title: "Manage group"))
            .voicePlaybackHeader()
        }
        .navigationDestination(isPresented: $showsFirstInvitation) {
            GroupInvitesView(
                store: store, exitGuard: exitGuard, exitOwner: invitationOwner,
                chatID: chat.id, startCreating: true, onBack: { showsFirstInvitation = false }
            )
            .modifier(GroupPanelNavigation(title: "Invitations"))
            .voicePlaybackHeader()
        }
        .onChange(of: showsFirstInvitation) { _, shown in
            if !shown { exitGuard.unregister(owner: invitationOwner) }
        }
        .onChange(of: groupInfo?.myRole) { _, role in
            if role != .admin {
                showsManagement = false
                showsFirstInvitation = false
            }
        }
        .onChange(of: isCurrentSession, initial: true) { _, current in
            if !current {
                groupInfo = nil
                showsManagement = false
                showsFirstInvitation = false
            }
        }
        .onReceive(store.chatAccessInvalidations) { chatID in
            guard chatID == chat.id else { return }
            groupInfo = nil
            showsManagement = false
            showsFirstInvitation = false
        }
        .task(id: chat.id) { await loadInfo() }
        .onReceive(store.$groupInfoByChatID) { infos in
            guard isCurrentSession else {
                groupInfo = nil
                showsManagement = false
                showsFirstInvitation = false
                return
            }
            if groupInfo != infos[chat.id] {
                groupInfo = infos[chat.id]
                infoRevision &+= 1
            }
        }
        .task(id: peerUID) { await loadRelationship() }
        .onReceive(store.socialInvalidations) { _ in
            guard isDM, !isChangingRelationship else { return }
            Task { await loadRelationship() }
        }
        .presenceScope(ChatPresenceDisplay.scope(for: chat), store: store)
        .confirmationDialog(
            safetyConfirmation?.title ?? "",
            isPresented: Binding(
                get: { safetyConfirmation != nil },
                set: { if !$0 { safetyConfirmation = nil } }),
            titleVisibility: .visible,
            presenting: safetyConfirmation
        ) { action in
            Button(action.buttonTitle, role: .destructive) {
                Task { await performSafetyAction(action) }
            }
            .accessibilityIdentifier(
                action == .leaveGroup
                    ? "group-leave-confirm-button" : "friend-action-confirm-button")
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message(displayName))
        }
        .alert(
            Text(
                failure?.operation.title ?? AppLanguage.localized("Couldn’t complete group action")),
            isPresented: Binding(
                get: { failure != nil && failure?.operation.isLoad == false },
                set: { if !$0 { failure = nil } }
            )
        ) {
            if let failure {
                Button("Retry") { retry(failure.operation) }
            }
            Button("OK", role: .cancel) { failure = nil }
        } message: {
            Text(failure?.message ?? "")
        }
    }

    private var creationNotice: some View {
        VStack(spacing: 10) {
            Label("Group created", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .foregroundStyle(.green)
            Text("Invite someone to get the conversation started.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
            Button {
                invitationOwner = UUID()
                showCreationNotice = false
                showsFirstInvitation = true
            } label: {
                Label("Create invitation", systemImage: "link.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
        }
        .padding(16)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
    }

    private var inspectorHeader: some View {
        HStack(spacing: 8) {
            if let onClose {
                CircularHeaderButton(systemImage: "xmark", action: onClose)
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("group-info-close-button")
            }
            Text(isDM ? LocalizedStringKey("Chat Info") : "Group Info")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .frame(minHeight: 44)
        .background(pageBackground)
    }

    private var hero: some View {
        let preview: ((URL) -> Void)? = isDM ? nil : { url in previewAvatar(url) }
        let diameter: CGFloat = usesDesignedPresentation ? (isDense ? 68 : 84) : 104
        return VStack(spacing: usesDesignedPresentation ? 3 : 6) {
            ChatPresenceContent(presence: store.presence) { presence in
                AvatarView(
                    url: avatarURL, displayName: displayName, diameter: diameter,
                    isOnline: ChatPresenceDisplay.isOnline(chat, in: presence), onPreview: preview
                )
                .padding(.bottom, usesDesignedPresentation ? 4 : 8)
                Text(displayName)
                    .font(usesDesignedPresentation ? .headline : .title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                if let subtitle = ChatPresenceDisplay.subtitle(
                    for: chat, in: presence,
                    language: AppLanguage(rawValue: languageRawValue) ?? .system)
                {
                    Text(subtitle)
                        .font(usesDesignedPresentation ? .caption : .subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    private func previewAvatar(_ url: URL) {
        guard let presenter = imagePresenter else { return }
        let type = UTType(filenameExtension: url.pathExtension)
        let mimeType = type?.conforms(to: .image) == true ? type?.preferredMIMEType : nil
        let image = MessageImageItem(
            id: url.absoluteString, url: url, contentType: mimeType ?? "image/jpeg",
            fileName: url.lastPathComponent, width: nil, height: nil)
        guard
            var gallery = MessageImageGallery(
                messageID: "avatar-\(chat.id)", items: [image], selectedID: image.id)
        else { return }
        gallery.conversationTitle = displayName
        presenter.present(gallery)
    }

    private func descriptionCard(_ description: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Description")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(description)
                .font(.body)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            ChahuaTheme.ChatBubble.incomingBackground(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 18)
        )
        .accessibilityElement(children: .combine)
    }

    private var groupLinks: some View {
        VStack(spacing: 0) {
            if isCurrentSession, groupInfo?.myRole == .admin {
                Button {
                    showsManagement = true
                } label: {
                    GroupInfoLinkLabel(title: "Manage group", symbol: "gearshape")
                }
                .accessibilityIdentifier("group-management-button")
                Divider()
            }
            GroupMembersLink(chat: chat, currentUserID: currentUserID, store: store)
            Divider()
            notificationMenu
        }
        .font(usesDesignedPresentation ? .subheadline : .body)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(isLeaving)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
    }

    private var contentLinks: some View {
        VStack(spacing: 0) {
            NavigationLink {
                ChatThreadsView(
                    store: store, chatID: chat.id, isGroup: !isDM, onOpenThread: onOpenThread
                )
                .modifier(GroupPanelNavigation(title: "Threads"))
                .voicePlaybackHeader()
            } label: {
                GroupInfoLinkLabel(title: "Threads", symbol: "bubble.left.and.bubble.right")
            }
            Divider()
            attachmentLink("Images", symbol: "photo", kind: .image)
            Divider()
            attachmentLink("Videos", symbol: "video", kind: .video)
            Divider()
            attachmentLink("Files", symbol: "doc", kind: .other)
        }
        .font(usesDesignedPresentation ? .subheadline : .body)
        .buttonStyle(.plain)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
    }

    private func attachmentLink(
        _ title: LocalizedStringKey, symbol: String, kind: ChatAttachmentKind
    ) -> some View {
        NavigationLink {
            ChatAttachmentsView(
                store: store, chatID: chat.id, kind: kind, onOpenMessage: onOpenMessage
            )
            .modifier(GroupPanelNavigation(title: title))
            .voicePlaybackHeader()
        } label: {
            GroupInfoLinkLabel(title: title, symbol: symbol)
        }
    }

    private var actions: some View {
        HStack(spacing: usesDesignedPresentation ? 6 : 12) {
            profileButton

            notificationMenu

            Button(action: onSearch) {
                GroupInfoActionLabel(systemImage: "magnifyingglass", title: "Search")
            }
            .accessibilityIdentifier("group-search-button")
            .accessibilityLabel("Search messages")
            .disabled(isLeaving)

            Menu {
                if relationship?.isFriend == true {
                    Button(
                        "Remove friend", systemImage: "person.badge.minus", role: .destructive
                    ) {
                        safetyConfirmation = .removeFriend
                    }
                }
                Button(
                    relationship?.blocking == true ? "Unblock" : "Block",
                    systemImage: "hand.raised.slash", role: .destructive
                ) {
                    safetyConfirmation = relationship?.blocking == true ? .unblock : .block
                }
                .disabled(relationship?.blocking == nil)
            } label: {
                GroupInfoActionLabel(
                    systemImage: "ellipsis", title: "More",
                    isProgressing: isLeaving || isChangingRelationship || isLoadingRelationship)
            }
            .accessibilityIdentifier("group-more-menu")
            .disabled(
                isLeaving || isUpdatingNotifications || isChangingRelationship
                    || (isDM
                        && (isLoadingRelationship || peerUID == nil || peerUID == currentUserID))
            )
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var profileButton: some View {
        if let peerUID {
            Button {
                openUserProfile(.init(uid: peerUID))
            } label: {
                GroupInfoActionLabel(systemImage: "person.crop.circle", title: "Profile")
            }
            .accessibilityLabel("Profile")
            .accessibilityIdentifier("chat-profile-button")
        }
    }

    private var isDM: Bool { chat.kind == .dm }

    private var peerUID: Int32? {
        isDM ? (groupInfo?.peer?.uid ?? chat.peer?.uid) : nil
    }

    private var displayName: String {
        isDM ? chat.chatDisplayName : nonEmpty(groupInfo?.name) ?? chat.chatDisplayName
    }

    private var description: String? {
        nonEmpty(groupInfo?.description)
    }

    private var avatarURL: URL? {
        if isDM { return chat.chatAvatarURL }
        guard let source = nonEmpty(groupInfo?.avatar ?? chat.avatar),
            let url = URL(string: source), url.host != nil,
            ["https", "http"].contains(url.scheme?.lowercased() ?? "")
        else { return nil }
        return url
    }

    private var listedChat: ChatListItem? {
        store.state.chats.first { $0.id == chat.id }
            ?? store.state.archivedChats.first { $0.id == chat.id }
    }

    private var notificationChat: ChatListItem {
        if let listedChat { return listedChat }
        guard let groupInfo else { return store.notificationChatSnapshot(chat) }
        return store.notificationChatSnapshot(
            chat.withNotificationState(
                mutedUntil: groupInfo.mutedUntil, muteOverride: groupInfo.muteOverride,
                isMuted: groupInfo.isMuted, archived: chat.archived))
    }

    private var isMuted: Bool {
        notificationChat.notificationMuted(defaults: store.state.notificationDefaults)
    }

    private var notificationButtonTitle: LocalizedStringKey {
        let current = notificationChat
        let defaults = store.state.notificationDefaults
        guard current.notificationMuted(defaults: defaults) else { return "Mute" }
        if !current.notificationPermanentlyMuted(defaults: defaults),
            let deadline = NotificationMuteDeadline.finiteDeadline(
                current.mutedUntil, language: AppLanguage(rawValue: languageRawValue) ?? .system)
        {
            return "until \(deadline)"
        }
        return "Unmute"
    }

    private var notificationMenu: some View {
        Menu {
            ChatNotificationMenuContent(
                chat: notificationChat, defaults: store.state.notificationDefaults,
                groupDetails: !isDM
            ) { request in
                Task { await updateNotifications(request) }
            }
        } label: {
            if isDM {
                GroupInfoActionLabel(
                    systemImage: isMuted ? "bell.slash" : "bell",
                    title: notificationButtonTitle,
                    isProgressing: isUpdatingNotifications)
            } else {
                GroupInfoLinkLabel(
                    title: "Notifications", symbol: isMuted ? "bell.slash" : "bell",
                    value: notificationStatus, busy: isUpdatingNotifications)
            }
        }
        .accessibilityIdentifier("group-notification-settings")
        .accessibilityLabel("Notification settings")
        .disabled(isLeaving || isUpdatingNotifications || isChangingRelationship)
    }

    private var notificationStatus: String {
        switch ChatNotificationState(
            chat: notificationChat, defaults: store.state.notificationDefaults)
        {
        case .on: AppLanguage.localized("On")
        case .muted: AppLanguage.localized("Muted")
        case .temporary: AppLanguage.localized("Temporarily muted")
        }
    }
    private func updateNotifications(_ request: UpdateNotificationSettingRequest?) async {
        guard !isUpdatingNotifications, !isLeaving, !isChangingRelationship, isCurrentSession
        else { return }
        isUpdatingNotifications = true
        defer { isUpdatingNotifications = false }
        do {
            let resolved: UpdateNotificationSettingRequest
            if let request {
                resolved = request
            } else {
                try await store.loadNotificationDefaults()
                guard let defaults = store.state.notificationDefaults else {
                    throw APIError.unavailable
                }
                resolved = ChatNotificationState.unmute(notificationChat, defaults: defaults)
            }
            guard isCurrentSession else { return }
            try await store.setNotificationSetting(chatID: chat.id, request: resolved)
        } catch is CancellationError {} catch {
            failure = .init(operation: .notifications(request), message: error.localizedDescription)
        }
    }

    private var isCurrentSession: Bool {
        store.sessionRevision == sessionRevision && store.currentUserProfile?.uid == currentUserID
    }

    private func loadInfo() async {
        guard isCurrentSession, !isLoadingInfo else { return }
        isLoadingInfo = true
        let revision = infoRevision
        defer { isLoadingInfo = false }

        do {
            let response = try await store.groupInfo(chatID: chat.id)
            try Task.checkCancellation()
            guard isCurrentSession else { return }
            // Separate lookup operands for the Swift 6.4 constraint solver.
            let chatID = chat.id
            let groupInfoByChatID = store.groupInfoByChatID
            groupInfo = groupInfoByChatID[chatID] ?? response
            store.trackNotificationExpiry(for: notificationChat)
            if failure?.operation.isLoad == true { failure = nil }
        } catch is CancellationError {
            // The navigation container cancelled this screen's task.
        } catch {
            guard isCurrentSession, infoRevision == revision else { return }
            failure = .init(operation: .load, message: error.localizedDescription)
        }
    }

    private func loadRelationship() async {
        guard let peerUID, peerUID != currentUserID, !isLoadingRelationship,
            store.currentUserProfile?.uid == currentUserID
        else { return }
        isLoadingRelationship = true
        defer { isLoadingRelationship = false }
        do {
            let response = try await store.friendRelationship(peerUID: peerUID)
            try Task.checkCancellation()
            guard store.currentUserProfile?.uid == currentUserID, self.peerUID == peerUID else {
                return
            }
            relationship = response
        } catch is CancellationError {} catch {
            failure = .init(operation: .relationship, message: error.localizedDescription)
        }
    }

    private func performSafetyAction(_ action: GroupInfoSafetyAction) async {
        if action == .leaveGroup {
            await leaveGroup()
            return
        }
        guard let peerUID, peerUID != currentUserID, !isChangingRelationship,
            !isUpdatingNotifications, !isLeaving,
            store.currentUserProfile?.uid == currentUserID
        else { return }
        isChangingRelationship = true
        defer { isChangingRelationship = false }
        do {
            switch action {
            case .removeFriend: try await store.removeFriend(peerUID: peerUID)
            case .block: try await store.setUserBlocked(peerUID: peerUID, blocked: true)
            case .unblock: try await store.setUserBlocked(peerUID: peerUID, blocked: false)
            case .leaveGroup: return
            }
        } catch is CancellationError {
            return
        } catch {
            failure = .init(operation: .safety(action), message: error.localizedDescription)
            return
        }
        guard store.currentUserProfile?.uid == currentUserID else { return }
        if action == .removeFriend {
            onLeave()
        } else {
            // Retry a failed refresh without repeating a mutation that already committed.
            relationship = nil
            await loadRelationship()
        }
    }

    private func leaveGroup() async {
        guard isCurrentSession, !isLeaving else { return }
        isLeaving = true
        failure = nil
        defer { isLeaving = false }

        do {
            try await store.leaveGroup(chatID: chat.id, uid: currentUserID)
            try Task.checkCancellation()
            onLeave()
        } catch is CancellationError {
            // Cancellation does not imply that the server rejected the leave.
        } catch {
            failure = .init(operation: .leave, message: error.localizedDescription)
        }
    }

    private func retry(_ operation: GroupInfoOperation) {
        failure = nil
        switch operation {
        case .load:
            Task { await loadInfo() }
        case .leave:
            Task { await leaveGroup() }
        case .notifications(let request):
            Task { await updateNotifications(request) }
        case .relationship:
            Task { await loadRelationship() }
        case .safety(let action):
            Task { await performSafetyAction(action) }
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct GroupInfoRootNavigation: ViewModifier {
    let hidesModalToolbar: Bool
    #if os(macOS)
        @Environment(\.chatInfoIsModal) private var chatInfoIsModal
    #endif

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(macOS)
            if chatInfoIsModal && hidesModalToolbar {
                content.toolbar(.hidden, for: .windowToolbar)
            } else {
                // Inline inspectors must not change the owning app window’s toolbar.
                content
            }
        #else
            content
        #endif
    }
}

/// Navigation-bar visibility is scoped to each pushed page, never the parent stack.
struct GroupInfoDestinationNavigation: ViewModifier {
    #if os(macOS)
        @Environment(\.chatInfoIsModal) private var chatInfoIsModal
    #endif

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
            content.toolbar(.visible, for: .navigationBar)
        #else
            if chatInfoIsModal {
                content.toolbar(.visible, for: .windowToolbar)
            } else {
                content
            }
        #endif
    }
}

private struct CloseGroupPanelKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var closeGroupPanel: (() -> Void)? {
        get { self[CloseGroupPanelKey.self] }
        set { self[CloseGroupPanelKey.self] = newValue }
    }
}

/// In a macOS NavigationStack the system Back button is in the window toolbar,
/// far from the inspector it controls. Keep the title and both actions inside
/// the panel. iOS owns navigation within its stack and retains native Back.
struct GroupPanelNavigation: ViewModifier {
    let title: LocalizedStringKey
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeGroupPanel) private var closePanel

    func body(content: Content) -> some View {
        #if os(macOS)
            content
                .navigationTitle("")
                .navigationBarBackButtonHidden(true)
                .modifier(GroupInfoRootNavigation(hidesModalToolbar: true))
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack(spacing: 8) {
                        CircularHeaderButton(systemImage: "chevron.backward") { dismiss() }
                            .accessibilityLabel("Back")
                        Text(title)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                            .frame(maxWidth: .infinity)
                        if let closePanel {
                            CircularHeaderButton(systemImage: "xmark", action: closePanel)
                                .accessibilityLabel("Close")
                        } else {
                            Color.clear.frame(
                                width: CircularHeaderIcon.diameter,
                                height: CircularHeaderIcon.diameter)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial)
                }
        #else
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
        #endif
    }
}

struct GroupInfoLinkLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    var value: String? = nil
    var busy = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 22)
            Text(title)
            Spacer(minLength: 0)
            if busy {
                ProgressView().controlSize(.small)
            } else if let value {
                Text(value).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(
                    .trailing)
            }
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

private struct GroupInfoActionLabel: View {
    let systemImage: String
    let title: LocalizedStringKey
    var isProgressing = false
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private var usesDesignedPresentation: Bool {
        #if os(macOS)
            true
        #else
            horizontalSizeClass == .regular
        #endif
    }

    private var iconSize: CGFloat {
        #if os(macOS)
            15
        #else
            usesDesignedPresentation ? 18 : 22
        #endif
    }

    var body: some View {
        VStack(spacing: usesDesignedPresentation ? 4 : 6) {
            if isProgressing {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: usesDesignedPresentation ? 20 : 24)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: iconSize, weight: .medium))
                    .frame(height: usesDesignedPresentation ? 20 : 24)
            }
            Text(title)
                .font(
                    usesDesignedPresentation
                        ? .caption.weight(.medium) : .subheadline.weight(.medium)
                )
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(Color.accentColor)
        .frame(maxWidth: .infinity)
        .padding(.vertical, usesDesignedPresentation ? 8 : 12)
        .contentShape(RoundedRectangle(cornerRadius: usesDesignedPresentation ? 9 : 18))
        .background(
            usesDesignedPresentation && colorScheme == .light
                ? .white : ChahuaTheme.ChatBubble.incomingBackground(for: colorScheme),
            in: RoundedRectangle(cornerRadius: usesDesignedPresentation ? 9 : 18))
    }
}

private enum GroupInfoOperation {
    case load
    case leave
    case notifications(UpdateNotificationSettingRequest?)
    case relationship
    case safety(GroupInfoSafetyAction)

    var isLoad: Bool {
        if case .load = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .load: AppLanguage.localized("Couldn’t load group info")
        case .leave: AppLanguage.localized("Couldn’t leave group")
        case .notifications: AppLanguage.localized("Couldn’t update notifications")
        case .relationship: AppLanguage.localized("Couldn’t load friendship")
        case .safety: AppLanguage.localized("Couldn’t update friendship")
        }
    }
}

private struct GroupInfoFailure: Identifiable {
    let operation: GroupInfoOperation
    let message: String

    var id: String {
        switch operation {
        case .load: "load"
        case .leave: "leave"
        case .notifications: "notifications"
        case .relationship: "relationship"
        case .safety: "safety"
        }
    }
}

private enum GroupInfoSafetyAction {
    case leaveGroup, removeFriend, block, unblock

    var title: String {
        switch self {
        case .leaveGroup: AppLanguage.localized("Leave group")
        case .removeFriend: AppLanguage.localized("Remove friend")
        case .block: AppLanguage.localized("Block user")
        case .unblock: AppLanguage.localized("Unblock user")
        }
    }

    var buttonTitle: LocalizedStringKey {
        switch self {
        case .leaveGroup: "Leave"
        case .removeFriend: "Remove"
        case .block: "Block"
        case .unblock: "Unblock"
        }
    }

    func message(_ name: String) -> String {
        switch self {
        case .leaveGroup: AppLanguage.localized("Are you sure you want to leave this group?")
        case .removeFriend: AppLanguage.localized("Remove \(name) from your friends?")
        case .block: AppLanguage.localized("Block \(name)?")
        case .unblock: AppLanguage.localized("Unblock \(name)?")
        }
    }
}

struct GroupMembersLink: View {
    let chat: ChatListItem
    let currentUserID: Int32
    let store: ChatStore

    var body: some View {
        NavigationLink {
            ScrollView {
                GroupMembersView(chatID: chat.id, currentUserID: currentUserID, store: store)
                    .padding(12)
            }
            .modifier(GroupPanelNavigation(title: "Members"))
            .voicePlaybackHeader()
        } label: {
            ChatPresenceContent(presence: store.presence) { snapshot in
                GroupInfoLinkLabel(
                    title: "Members", symbol: "person.2",
                    value: snapshot.groupPresence[chat.id]?.memberCount.formatted())
            }
        }
    }
}
