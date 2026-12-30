import ChahuaAPI
import SwiftUI

#if os(iOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

/// Standalone profiles are loaded directly by UID, as in the PWA.
/// Safety mutations reuse ChatStore so presence, receipts and chat-list authorization invalidate together.
struct UserProfileView: View {
    let uid: Int32
    let currentUserID: Int32
    @ObservedObject var store: ChatStore
    // Modal owners clear their own selection; NavigationStack's dismiss can target a push instead.
    var onClose: (() -> Void)? = nil
    var requestContext: FriendRequestProfileContext? = nil
    let sourceGroupID: String?
    let onOpenChat: (ChatListItem) -> Void

    @State private var details: ProfileDetails?
    private var user: MemberSummary? { details?.member }
    @State private var relationship: FriendRelationshipResponse?
    @State private var policy: FriendVerificationSettings?
    @State private var verificationMessage = ""
    @State private var loading = false
    @State private var busy = false
    @State private var error: String?
    @State private var loadFailed = false
    @State private var canDecide = false
    @State private var decision: FriendRequestDecision?
    @State private var notice: String?
    @State private var confirmation: SafetyAction?
    @State private var loadRevision = 0
    @State private var reloadPending = false
    @State private var presentationSessionRevision: Int
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    init(
        uid: Int32, currentUserID: Int32, store: ChatStore,
        onClose: (() -> Void)? = nil,
        requestContext: FriendRequestProfileContext? = nil,
        sourceGroupID: String? = nil,
        onOpenChat: @escaping (ChatListItem) -> Void
    ) {
        self.uid = uid
        _details = State(initialValue: store.cachedProfiles[uid])
        self.currentUserID = currentUserID
        self.store = store
        self.onClose = onClose
        self.requestContext = requestContext
        self.sourceGroupID = sourceGroupID
        self.onOpenChat = onOpenChat
        _presentationSessionRevision = State(initialValue: store.sessionRevision)
    }

    private var currentSession: Bool {
        store.currentUserProfile?.uid == currentUserID
            && store.sessionRevision == presentationSessionRevision
    }

    var visibleRequestContext: FriendRequestProfileContext? {
        guard currentSession, requestContext?.peerUID == uid
        else { return nil }
        return requestContext
    }

    private enum SafetyAction: Identifiable {
        case remove
        case block
        case unblock
        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .remove: "Remove friend"
            case .block: "Block"
            case .unblock: "Unblock"
            }
        }
    }

    var body: some View {
        profileSurface
            .navigationTitle("")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(
                    onClose != nil || usesCompactProfileCard ? .hidden : .visible,
                    for: .navigationBar
                )
                .background(ConversationSwipeBack())
            #else
                .toolbar(.hidden, for: .windowToolbar)
            #endif
            .task(id: uid) { await load() }
            .onReceive(store.groupMemberChanges) { change in
                if change.uid == uid || change.uid == currentUserID {
                    if change.member == nil { details = store.cachedProfiles[uid] }
                    invalidateProfile()
                }
            }
            .onReceive(store.socialInvalidations) { _ in invalidateProfile() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { invalidateProfile() }
            }
            .confirmationDialog(
                confirmation?.title ?? "",
                isPresented: Binding(
                    get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
                ), titleVisibility: .visible
            ) {
                if let confirmation {
                    Button(confirmation.title, role: .destructive) {
                        Task { await performSafety(confirmation) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Change your relationship with this user?")
            }
    }

    @ViewBuilder
    private var profileSurface: some View {
        if loadFailed {
            ContentUnavailableView {
                Label("Couldn’t load profile", systemImage: "exclamationmark.circle")
            } description: {
                Text("Check your connection and try again.")
            } actions: {
                Button("Retry") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(loading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(profileBackground.ignoresSafeArea())
            .overlay(alignment: .topLeading) { closeButton }
        } else {
            profileScroll
        }
    }

    @ViewBuilder
    private var closeButton: some View {
        if let onClose {
            CircularHeaderButton(systemImage: "xmark", action: onClose)
                .accessibilityLabel("Close")
                .padding(4)
        }
    }

    private var profileScroll: some View {
        ScrollView {
            VStack(spacing: usesCompactProfileCard ? 18 : 24) {
                profileContents
            }
            .frame(maxWidth: usesCompactProfileCard ? 400 : 560)
            .padding(.horizontal, usesCompactProfileCard ? 16 : 20)
            .padding(.top, usesCompactProfileCard ? 36 : (onClose != nil ? 12 : 24))
            .padding(.bottom, usesCompactProfileCard ? 16 : 32)
            .frame(maxWidth: .infinity)
        }
        .background(profileBackground.ignoresSafeArea())
        .overlay(alignment: .topLeading) {
            if usesCompactProfileCard { closeButton }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !usesCompactProfileCard, let onClose {
                HStack {
                    CircularHeaderButton(systemImage: "xmark", action: onClose)
                        .accessibilityLabel("Close")
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private var profileContents: some View {
        if let user, currentSession {
            profileHero(user)
            if relationship?.isFriend == false {
                if relationship?.hasPendingOutgoingRequest == true,
                    relationship?.blocking != true, relationship?.blockedBy != true
                {
                    let name =
                        user.username.flatMap { $0.isEmpty ? nil : $0 }
                        ?? AppLanguage.localized("UID \(String(uid))")
                    requestStatus(
                        "Friend request sent", symbol: "clock",
                        detail: "Waiting for \(name) to respond.")
                } else if decision == .reject {
                    requestStatus("Request declined", symbol: "xmark.circle")
                }
            }
            actionCards
            if let details {
                ForumProfileView(details: details)
                if uid != currentUserID, let count = details.commonGroupCount, count > 0 {
                    CommonGroupsView(store: store, uid: uid, count: count) { id in
                        Task { await openChat(id) }
                    }
                    .id(loadRevision)
                    .disabled(busy)
                }
            }
            if uid != currentUserID {
                if let context = visibleRequestContext,
                    !context.needsDecision || (canDecide && relationship?.isFriend != true)
                {
                    requestDetails(context)
                }
                if relationship?.isFriend == true {
                    friendSettings
                }
                if let chatID = relationship?.dmChatId {
                    VStack(spacing: 0) {
                        attachmentLink("Images", symbol: "photo", kind: .image, chatID: chatID)
                        Divider().padding(.leading, 42)
                        attachmentLink("Videos", symbol: "video", kind: .video, chatID: chatID)
                        Divider().padding(.leading, 42)
                        attachmentLink("Files", symbol: "doc", kind: .other, chatID: chatID)
                    }
                    .buttonStyle(.plain)
                    .background(
                        usesCompactProfileCard ? actionBackground : cardBackground,
                        in: RoundedRectangle(cornerRadius: 14))
                }
                if let sourceGroupID {
                    ProfileMemberManagementLink(
                        store: store, chatID: sourceGroupID, uid: uid, account: currentUserID,
                        onClose: onClose
                    )
                    .id(sourceGroupID)
                }
                if hasRelationshipStatus {
                    relationshipStatus
                }
                if let policy { requestSection(policy) }
            }
        } else if loading {
            VStack(spacing: 14) {
                Circle().frame(width: profileAvatarDiameter, height: profileAvatarDiameter)
                RoundedRectangle(cornerRadius: 5).frame(width: 160, height: 18)
                RoundedRectangle(cornerRadius: 5).frame(width: 110, height: 14)
                ProgressView("Loading profile…").foregroundStyle(.secondary)
            }
            .foregroundStyle(.quaternary)
            .frame(maxWidth: .infinity)
        }
        if busy {
            ProgressView()
                .frame(maxWidth: .infinity)
        }
        if let notice {
            Text(notice)
                .font(usesCompactProfileCard ? .callout : .body)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.updatesFrequently)
        }
        if let error {
            Text(error).foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func requestStatus(
        _ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey? = nil
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            usesCompactProfileCard ? actionBackground : cardBackground,
            in: RoundedRectangle(cornerRadius: 14))
    }

    private func attachmentLink(
        _ title: LocalizedStringKey, symbol: String, kind: ChatAttachmentKind, chatID: String
    ) -> some View {
        NavigationLink {
            ProfileAttachmentBrowser(
                store: store, currentUserID: currentUserID, chatID: chatID, kind: kind
            )
            .modifier(GroupPanelNavigation(title: title))
            .environment(\.closeGroupPanel, onClose)
            .voicePlaybackHeader()
            .id(chatID)
        } label: {
            settingLabel(title, symbol: symbol)
        }
    }

    private var friendSettings: some View {
        VStack(spacing: 0) {
            NavigationLink {
                FriendPrivacySettingsView(store: store, peerUID: uid, peer: user)
                    .id(uid)
                    .modifier(GroupPanelNavigation(title: "Privacy Settings"))
                    .voicePlaybackHeader()
            } label: {
                settingLabel("Privacy Settings", symbol: "lock")
            }
            if let chatID = relationship?.dmChatId, let chat = store.chat(id: chatID) {
                Divider().padding(.leading, 42)
                NavigationLink {
                    ChatNotificationSettingsView(store: store, chat: chat)
                        .modifier(GroupPanelNavigation(title: "Notification settings"))
                        #if os(iOS)
                            .navigationBarBackButtonHidden(true)
                        #endif
                        .voicePlaybackHeader()
                } label: {
                    settingLabel("Notifications", symbol: "bell", chat: chat)
                }
            }
        }
        .buttonStyle(.plain)
        .background(
            usesCompactProfileCard ? actionBackground : cardBackground,
            in: RoundedRectangle(cornerRadius: 14))
    }

    private func settingLabel(
        _ title: LocalizedStringKey, symbol: String, chat: ChatListItem? = nil
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.blue).frame(width: 20)
            Text(title)
            Spacer()
            if let chat {
                Text(
                    chat.notificationMuted(defaults: store.state.notificationDefaults)
                        ? LocalizedStringKey("Muted") : "On"
                )
                .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: usesCompactProfileCard ? 42 : 50)
        .contentShape(Rectangle())
    }

    private func requestDetails(_ context: FriendRequestProfileContext) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(context.needsDecision ? LocalizedStringKey("Friend request") : "Request details")
                .font(.headline)
            if let question = context.question {
                Text(verbatim: question).font(.subheadline.weight(.semibold)).foregroundStyle(
                    .secondary
                )
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            }
            if let message = context.message, !message.isEmpty {
                Text(verbatim: message)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else {
                Text("No message included").foregroundStyle(.secondary)
            }
            if context.needsDecision && canDecide {
                Divider()
                HStack(spacing: 10) {
                    Button {
                        Task { await decide(context, .accept) }
                    } label: {
                        Text("Approve").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Button(role: .destructive) {
                        Task { await decide(context, .reject) }
                    } label: {
                        Text("Decline").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.large)
                .disabled(busy || loading || !store.canFetchHistory)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(usesCompactProfileCard ? 14 : 20)
        .background(
            usesCompactProfileCard ? actionBackground : cardBackground,
            in: RoundedRectangle(cornerRadius: usesCompactProfileCard ? 12 : 20)
        )
        .accessibilityIdentifier("friend-request-details")
    }

    private var usesCompactProfileCard: Bool {
        #if os(macOS)
            true
        #else
            UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    private var profileAvatarDiameter: CGFloat {
        guard usesCompactProfileCard else { return 112 }
        #if os(macOS)
            return 88
        #else
            return 96
        #endif
    }

    private var profileNameSize: CGFloat {
        guard usesCompactProfileCard else { return 28 }
        #if os(macOS)
            return 22
        #else
            return 24
        #endif
    }

    private func profileHero(_ user: MemberSummary) -> some View {
        let username = user.username.flatMap { $0.isEmpty ? nil : $0 }
        return VStack(spacing: usesCompactProfileCard ? 10 : 14) {
            AvatarView(
                url: user.avatarUrl.flatMap(URL.init(string:)),
                displayName: username ?? String(uid), diameter: profileAvatarDiameter
            )
            .overlay {
                Circle().strokeBorder(.white, lineWidth: usesCompactProfileCard ? 0 : 4)
            }
            .shadow(color: .black.opacity(usesCompactProfileCard ? 0 : 0.12), radius: 16, y: 8)
            VStack(spacing: usesCompactProfileCard ? 4 : 14) {
                Text(verbatim: username ?? AppLanguage.localized("UID \(String(uid))"))
                    .font(.system(size: profileNameSize, weight: .bold))
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                HStack(spacing: usesCompactProfileCard ? 6 : 8) {
                    if username != nil {
                        Text("UID \(String(uid))")
                            .font(usesCompactProfileCard ? .caption : .subheadline)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let name = user.userGroup?.name, !name.isEmpty {
                        Text(name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(profileTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, usesCompactProfileCard ? 2 : 3)
                            .background(
                                profileTint.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                if uid != currentUserID {
                    ChatPresenceContent(presence: store.presence) { snapshot in
                        if let status = snapshot.userPresence[uid],
                            status.online || status.away == true || status.lastSeenAt != nil
                                || status.lastSeenBucket != nil
                        {
                            TimelineView(.periodic(from: .now, by: 60)) { time in
                                Text(verbatim: UserPresenceDisplay.subtitle(status, now: time.date))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .presenceScope(PresenceScope(userIDs: [uid]), store: store)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, usesCompactProfileCard ? 0 : 8)
    }

    private var actionCards: some View {
        HStack(alignment: .top, spacing: usesCompactProfileCard ? 8 : 10) {
            if uid != currentUserID {
                if relationship?.isFriend == true {
                    messageCard
                } else if !canDecide, relationship?.hasPendingOutgoingRequest != true,
                    decision == nil,
                    relationship != nil
                {
                    Button {
                        Task { await loadPolicy() }
                    } label: {
                        actionCard("Add Friend", symbol: "person.badge.plus", primary: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canRequestFriendship)
                }
            }
            forumProfileCard
            Menu {
                Button("Copy ID", systemImage: "doc.on.doc") { copyID() }
                if uid != currentUserID {
                    if relationship?.isFriend == true {
                        Button(
                            "Remove friend", systemImage: "person.badge.minus", role: .destructive
                        ) {
                            confirmation = .remove
                        }
                        .disabled(busy || loading)
                    }
                    if let blocking = relationship?.blocking {
                        if blocking {
                            Button("Unblock", systemImage: "hand.raised.slash") {
                                confirmation = .unblock
                            }
                            .disabled(busy || loading)
                        } else {
                            Button("Block", systemImage: "hand.raised", role: .destructive) {
                                confirmation = .block
                            }
                            .disabled(busy || loading)
                        }
                    }
                }
            } label: {
                actionCard("More", symbol: "ellipsis")
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
        }
    }

    private func actionCard(
        _ title: LocalizedStringKey, symbol: String, primary: Bool = false
    ) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: usesCompactProfileCard ? 16 : 18, weight: .medium))
                .frame(height: usesCompactProfileCard ? 19 : 21)
            Text(title)
                .font(.caption.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(primary ? Color.white : (usesCompactProfileCard ? .blue : .accentColor))
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: usesCompactProfileCard ? 82 : 90)
        .background(
            primary
                ? (usesCompactProfileCard ? Color.blue : Color.accentColor)
                : (usesCompactProfileCard ? actionBackground : cardBackground),
            in: RoundedRectangle(cornerRadius: usesCompactProfileCard ? 12 : 18, style: .continuous)
        )
        .contentShape(
            RoundedRectangle(cornerRadius: usesCompactProfileCard ? 12 : 18, style: .continuous))
    }

    private var messageCard: some View {
        Button {
            if let id = relationship?.dmChatId {
                Task { await openChat(id) }
            }
        } label: {
            actionCard("Message", symbol: "message.fill", primary: true)
        }
        .buttonStyle(.plain)
        .disabled(busy || loading || relationship?.dmChatId == nil)
    }

    @ViewBuilder
    private var forumProfileCard: some View {
        if let base = store.currentUserProfile?.forumSpaceUrl,
            let destination = URL(string: base + String(uid)),
            ["http", "https"].contains(destination.scheme?.lowercased() ?? ""),
            destination.host != nil
        {
            Link(destination: destination) {
                actionCard("Forum Profile", symbol: "globe")
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var relationshipStatus: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let relationship {
                if relationship.blocking == true {
                    Text("Unblock this user before sending a friend request.")
                } else if relationship.blockedBy == true {
                    Text("This user is not accepting requests.")
                }
                if relationship.isFriend == true, relationship.dmChatId == nil {
                    Text("Messaging is unavailable for this user.")
                }
            } else if !loading {
                Text("Relationship unavailable")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var hasRelationshipStatus: Bool {
        guard let relationship else { return !loading }
        return relationship.blocking == true
            || relationship.blockedBy == true
            || (relationship.isFriend == true && relationship.dmChatId == nil)
    }

    private var canRequestFriendship: Bool {
        !busy && !loading && !canDecide && decision == nil
            && relationship?.isFriend == false
            && relationship?.hasPendingOutgoingRequest == false
            && relationship?.blocking == false
            && relationship?.blockedBy == false
    }

    private var profileTint: Color {
        let group = user?.userGroup
        let darkHex = group?.chatGroupColorDark.flatMap { $0.isEmpty ? nil : $0 }
        let hex = colorScheme == .dark ? darkHex ?? group?.chatGroupColor : group?.chatGroupColor
        return hex.flatMap { bubbleColor(hex: $0) }
            ?? bubbleColorForUser(uid: uid, dark: colorScheme == .dark)
    }

    private var groupedBackground: Color {
        #if os(iOS)
            Color(uiColor: .systemGroupedBackground)
        #else
            Color(nsColor: .windowBackgroundColor)
        #endif
    }

    private var cardBackground: Color {
        #if os(iOS)
            Color(uiColor: .secondarySystemGroupedBackground)
        #else
            Color(nsColor: .controlBackgroundColor)
        #endif
    }

    private var profileBackground: Color {
        usesCompactProfileCard ? cardBackground : groupedBackground
    }

    private var actionBackground: Color {
        #if os(iOS)
            Color(uiColor: .systemGroupedBackground)
        #else
            Color(nsColor: .quaternaryLabelColor).opacity(0.25)
        #endif
    }

    private func copyID() {
        #if os(iOS)
            UIPasteboard.general.string = String(uid)
        #elseif os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(String(uid), forType: .string)
        #endif
        notice = AppLanguage.localized("ID copied")
    }

    private func requestSection(_ policy: FriendVerificationSettings) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Friend Request").font(.headline)
            if policy.mode == .forbid {
                Text("This user is not accepting requests.").foregroundStyle(.secondary)
            } else {
                if policy.mode == .question {
                    Text(policy.question ?? "").font(.headline)
                }
                if policy.mode != .direct {
                    TextField(
                        policy.mode == .question ? "Your answer" : "Verification message",
                        text: $verificationMessage, axis: .vertical
                    )
                    .textFieldStyle(.plain)
                    .padding(12)
                    .background(groupedBackground, in: RoundedRectangle(cornerRadius: 12))
                    Text("Up to 200 characters").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Send a direct friend request?")
                }
                Button("Send Request") { Task { await sendRequest() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        busy || loading || !validMessage
                            || relationship?.hasPendingOutgoingRequest == true)
            }
            Button("Cancel") { self.policy = nil }
                .disabled(busy)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(usesCompactProfileCard ? 14 : 20)
        .background(
            usesCompactProfileCard ? actionBackground : cardBackground,
            in: RoundedRectangle(cornerRadius: usesCompactProfileCard ? 12 : 20))
    }

    private var validMessage: Bool {
        policy?.mode == .direct
            || (!verificationMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && verificationMessage.count <= 200)
    }

    private func load() async {
        guard currentSession else { return }
        reloadPending = true
        guard !loading, !busy else { return }
        loading = true
        loadFailed = false
        defer { loading = false }
        repeat {
            reloadPending = false
            let requestRevision = loadRevision
            do {
                let profile = try await store.profileDetails(uid: uid, groupID: sourceGroupID)
                try Task.checkCancellation()
                guard currentSession else { return }
                guard requestRevision == loadRevision else { continue }
                let relation: FriendRelationshipResponse?
                if uid == currentUserID {
                    relation = nil
                } else {
                    relation = try await store.friendRelationship(peerUID: uid)
                }
                try Task.checkCancellation()
                guard currentSession else { return }
                guard requestRevision == loadRevision else { continue }
                var actionable = false
                if let context = visibleRequestContext, context.needsDecision,
                    decision == nil, relation?.isFriend != true
                {
                    let snapshot = try await store.listFriendRequests(
                        archived: context.status == .archived)
                    try Task.checkCancellation()
                    guard currentSession else { return }
                    guard requestRevision == loadRevision else { continue }
                    actionable = context.stillActionable(in: snapshot.requests, for: currentUserID)
                }
                details = profile
                canDecide = actionable
                relationship = relation
                if relation?.isFriend == true || relation?.hasPendingOutgoingRequest == true
                    || actionable
                {
                    policy = nil
                }
            } catch is CancellationError {} catch {
                guard currentSession else { return }
                if requestRevision == loadRevision {
                    loadFailed = true
                    details = nil
                    relationship = nil
                    canDecide = false
                }
            }
        } while reloadPending && !Task.isCancelled
    }

    private func invalidateProfile() {
        // Fence the current read synchronously before a queued task can publish a stale
        // friendship. A coalesced trailing read also covers invalidation during mutations.
        loadRevision &+= 1
        policy = nil
        reloadPending = true
        Task { await load() }
    }

    private func finishRelationshipAction() {
        busy = false
        if reloadPending { Task { await load() } }
    }

    private func decide(_ context: FriendRequestProfileContext, _ choice: FriendRequestDecision)
        async
    {
        guard currentSession, context == visibleRequestContext, canDecide, !reloadPending,
            decision == nil, !busy, !loading
        else { return }
        busy = true
        error = nil
        defer { finishRelationshipAction() }
        do {
            try await store.decideFriendRequest(id: context.id, decision: choice)
            guard currentSession else { return }
            decision = choice
            canDecide = false
            reloadPending = true
            if choice == .accept { await store.refreshActiveChats() }
        } catch {
            guard currentSession else { return }
            // A second device may have already handled this request.
            reloadPending = true
            if !(error is CancellationError) {
                self.error = AppLanguage.localized("Couldn’t update friendship")
            }
        }
    }

    private func loadPolicy() async {
        guard canRequestFriendship, currentSession else { return }
        busy = true
        error = nil
        let requestRevision = loadRevision
        defer { finishRelationshipAction() }
        do {
            // Re-read authorization at entry; a historical DM is never evidence of friendship.
            let relation = try await store.friendRelationship(peerUID: uid)
            let policy = try await store.friendAddInfo(uid: uid)
            guard currentSession,
                requestRevision == loadRevision
            else { return }
            relationship = relation
            guard relation.isFriend == false, relation.hasPendingOutgoingRequest == false,
                relation.blocking == false, relation.blockedBy == false
            else {
                notice =
                    hasRelationshipStatus || relationship?.isFriend == true
                        || relationship?.hasPendingOutgoingRequest == true
                    ? nil
                    : AppLanguage.localized(
                        "A request is already pending or this relationship cannot accept a new request."
                    )
                return
            }
            self.policy = policy
        } catch is CancellationError {} catch {
            self.error = AppLanguage.localized("Couldn’t update friendship")
        }
    }

    private func sendRequest() async {
        guard !busy, validMessage, let policy, policy.mode != .forbid,
            currentSession
        else { return }
        busy = true
        error = nil
        let requestRevision = loadRevision
        defer { finishRelationshipAction() }
        do {
            let current = try await store.friendRelationship(peerUID: uid)
            guard currentSession,
                requestRevision == loadRevision
            else { return }
            relationship = current
            guard current.isFriend == false, current.hasPendingOutgoingRequest == false,
                current.blocking == false, current.blockedBy == false
            else {
                self.policy = nil
                notice =
                    hasRelationshipStatus || relationship?.isFriend == true
                        || relationship?.hasPendingOutgoingRequest == true
                    ? nil
                    : AppLanguage.localized(
                        "A request is already pending or this relationship cannot accept a new request."
                    )
                return
            }
            _ = try await store.createFriendRequest(
                toUID: uid,
                message: policy.mode == .direct
                    ? nil : verificationMessage.trimmingCharacters(in: .whitespacesAndNewlines))
            guard currentSession else { return }
            // The committed request must not be repeated if the following refresh fails.
            self.policy = nil
            notice = nil
            relationship = nil
            reloadPending = true
            await store.refreshActiveChats()
        } catch is CancellationError {} catch {
            self.error = AppLanguage.localized("Couldn’t update friendship")
        }
    }

    private func performSafety(_ action: SafetyAction) async {
        guard !busy, currentSession else { return }
        busy = true
        error = nil
        defer { finishRelationshipAction() }
        do {
            switch action {
            case .remove: try await store.removeFriend(peerUID: uid)
            case .block: try await store.setUserBlocked(peerUID: uid, blocked: true)
            case .unblock: try await store.setUserBlocked(peerUID: uid, blocked: false)
            }
            guard currentSession else { return }
            policy = nil
            relationship = nil
            notice = nil
            decision = nil
            reloadPending = true
            await store.refreshActiveChats()
        } catch is CancellationError {} catch {
            self.error = AppLanguage.localized("Couldn’t update friendship")
        }
    }

    private func openChat(_ id: String) async {
        guard !busy, currentSession else { return }
        busy = true
        error = nil
        let requestRevision = loadRevision
        defer { finishRelationshipAction() }
        do {
            let chat = try await store.socialChat(id: id)
            try Task.checkCancellation()
            guard currentSession,
                requestRevision == loadRevision
            else { return }
            onOpenChat(chat)
        } catch is CancellationError {} catch {
            guard currentSession,
                requestRevision == loadRevision
            else { return }
            self.error = AppLanguage.localized("Couldn’t open conversation")
        }
    }
}
