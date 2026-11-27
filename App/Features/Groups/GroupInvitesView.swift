import ChahuaAPI
import Foundation
import SwiftUI

#if os(iOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

struct GroupInvitesView: View {
    @ObservedObject var store: ChatStore
    @ObservedObject var exitGuard: FormExitGuard
    let exitOwner: UUID
    let chatID: String
    let onBack: () -> Void
    @State private var groupInfo: GroupInfoResponse?
    @State private var accountUID: Int32?
    @State private var sessionRevision: Int
    @State private var accessRevoked = false
    @State private var loading = false
    @State private var busy = false
    @State private var invites: [GroupInvite] = []
    @State private var nextCursor: String?
    @State private var loadingMore = false
    @State private var pageError: String?
    @State private var type = GroupInviteType.generic
    @State private var target: MemberSummary?
    @State private var requiredGroup: SocialGroupSummary?
    @State private var destination: ChatListItem?
    @State private var expires = false
    @State private var expiry: Date
    @State private var initialExpiry: Date
    @State private var revoking: GroupInvite?
    @State private var error: String?
    @State private var notice: String?
    @State private var sendAttempts: [String: GroupInviteSendAttempt] = [:]
    @State private var failedSend: GroupInviteSendAttempt?
    @State private var sendConfirmation: GroupInviteSendConfirmation?
    @State private var operationTask: Task<Void, Never>?

    init(
        store: ChatStore, exitGuard: FormExitGuard, exitOwner: UUID,
        chatID: String, onBack: @escaping () -> Void
    ) {
        self.store = store
        self.exitGuard = exitGuard
        self.exitOwner = exitOwner
        self.chatID = chatID
        self.onBack = onBack
        _groupInfo = State(initialValue: store.groupInfoByChatID[chatID])
        _accountUID = State(initialValue: store.currentUserProfile?.uid)
        _sessionRevision = State(initialValue: store.sessionRevision)
        let initialExpiry = Date().addingTimeInterval(86_400)
        _initialExpiry = State(initialValue: initialExpiry)
        _expiry = State(initialValue: initialExpiry)
    }

    var body: some View {
        Form {
            if loading { ProgressView("Loading invitations…") }
            if let error {
                Section {
                    Text(error).foregroundStyle(.red)
                    Button("Refresh") { Task { await load() } }.disabled(busy || loading)
                }
            }
            if authorized {
                Section("Create invitation") {
                    Picker("Type", selection: $type) {
                        Text("Anyone with the link").tag(GroupInviteType.generic)
                        Text("Specific user").tag(GroupInviteType.targeted)
                        Text("Members of another group").tag(GroupInviteType.membership)
                    }
                    if type == .targeted {
                        NavigationLink {
                            GroupInviteUserPicker(store: store) {
                                guard authorized, !busy else { return }
                                target = $0
                            }
                            .voicePlaybackHeader()
                        } label: {
                            if let target {
                                Text(target.username ?? String(target.uid))
                            } else {
                                Text("Choose recipient")
                            }
                        }
                    }
                    if type == .membership {
                        NavigationLink {
                            GroupInviteGroupPicker(store: store, title: "Prerequisite Group") {
                                guard authorized, !busy else { return }
                                requiredGroup = $0
                            }
                            .voicePlaybackHeader()
                        } label: {
                            if let requiredGroup {
                                Text(requiredGroup.name)
                            } else {
                                Text("Choose prerequisite group")
                            }
                        }
                    }
                    Toggle("Set expiry", isOn: $expires)
                        .accessibilityIdentifier("group-invite-expiry")
                    if expires { DatePicker("Expires", selection: $expiry, in: Date()...) }
                    Button("Create invitation") {
                        operationTask = Task { await create() }
                    }
                    .disabled(
                        busy || (type == .targeted && target == nil)
                            || (type == .membership && requiredGroup == nil)
                            || (expires && expiry <= Date())
                    )
                    .accessibilityIdentifier("group-invite-create")
                    if type != .generic {
                        Button("Create and send invitation") {
                            operationTask = Task { await prepareSend() }
                        }
                        .disabled(!canCreate)
                    }
                }
                Section("Send invite card") {
                    NavigationLink {
                        GroupInviteDestinationPicker(store: store) {
                            guard authorized, !busy else { return }
                            destination = $0
                        }
                        .voicePlaybackHeader()
                    } label: {
                        if let destination {
                            Text(destination.chatDisplayName)
                        } else {
                            Text("Choose destination chat")
                        }
                    }
                    Text("Sends an invitation card, not a forwarded message.").font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Invitations") {
                    if invites.isEmpty && !loading {
                        Text("No invitations").foregroundStyle(.secondary)
                    }
                    ForEach(invites) { invite in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(invite.code).font(.headline).textSelection(.enabled)
                            Text(invite.status + " · " + invite.inviteType.rawValue).font(
                                .subheadline)
                            if let target = invite.targetUid { Text("Recipient: \(target)") }
                            if let required = invite.requiredChatId {
                                Text("Required group: \(required)")
                            }
                            if let expiry = invite.expiresAt {
                                Text("Expires \(expiry.formatted())")
                            }
                            HStack {
                                Button("Copy URL") { copy(invite) }
                                Button("Send card") {
                                    operationTask = Task { await prepareSend(invite) }
                                }
                                .disabled(invite.inviteType == .generic && destination == nil)
                                Button("Revoke", role: .destructive) { revoking = invite }
                            }
                            .disabled(busy || !invite.isActive)
                        }
                        .padding(.vertical, 6)
                    }
                    if loadingMore {
                        ProgressView("Loading invitations…")
                    } else if let pageError {
                        Text(pageError).foregroundStyle(.secondary)
                        Button("Retry") { Task { await load(more: true) } }
                    } else if nextCursor != nil {
                        Button("Load More") { Task { await load(more: true) } }
                    }
                }
            } else if !loading && error == nil {
                Text("Only group administrators can manage invitations.")
            }
            if busy { ProgressView() }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let failedSend {
                Section {
                    Text(
                        "Invitation created. The card has not been confirmed sent. Retry without creating another invitation."
                    )
                    Button("Retry sending card") {
                        operationTask = Task { await prepareRetry(failedSend) }
                    }
                    .disabled(!failedSend.invite.isActive)
                }
            }
        }
        .disabled(busy || loading || loadingMore || !isCurrentSession)
        .navigationTitle("Group Invitations")
        .formBackProtection(exitGuard, onBack: onBack)
        .onChange(of: isDirty, initial: true) { _, _ in refreshExitProtection() }
        .onChange(of: busy) { _, _ in refreshExitProtection() }
        .onChange(of: authorized) { _, allowed in
            if !allowed {
                accessRevoked = true
                operationTask?.cancel()
                revoking = nil
                sendConfirmation = nil
                failedSend = nil
                sendAttempts = [:]
                invites = []
                nextCursor = nil
                pageError = nil
            }
            refreshExitProtection()
        }
        .onReceive(store.$groupInfoByChatID) { infos in
            guard isCurrentSession, let info = infos[chatID] else { return }
            groupInfo = info
        }
        .onReceive(store.chatAccessInvalidations) { invalidatedChatID in
            guard invalidatedChatID == chatID else { return }
            accessRevoked = true
            operationTask?.cancel()
            revoking = nil
            sendConfirmation = nil
            failedSend = nil
            sendAttempts = [:]
            invites = []
            nextCursor = nil
            pageError = nil
            refreshExitProtection()
        }
        .task(id: chatID) { await load() }
        .onDisappear {
            operationTask?.cancel()
            sendConfirmation = nil
        }
        .confirmationDialog(
            "Revoke invitation?",
            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
            titleVisibility: .visible
        ) {
            if let invite = revoking {
                Button("Revoke", role: .destructive) {
                    operationTask = Task { await revoke(invite) }
                }
            }
            Button("Cancel", role: .cancel) { revoking = nil }
        } message: {
            Text("This invitation link will no longer allow anyone to join.")
        }
        .confirmationDialog(
            "Send invitation card?",
            isPresented: Binding(
                get: { sendConfirmation != nil },
                set: { if !$0 { sendConfirmation = nil } }),
            titleVisibility: .visible
        ) {
            if let confirmation = sendConfirmation {
                Button("Send card") {
                    sendConfirmation = nil
                    operationTask = Task {
                        switch confirmation.action {
                        case .create(let body):
                            await create(body: body, destination: confirmation.destination)
                        case .send(let invite):
                            await share(invite, destination: confirmation.destination)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) { sendConfirmation = nil }
        } message: {
            if let confirmation = sendConfirmation {
                Text("Send an invitation card to \(confirmation.destination.chatDisplayName)?")
            }
        }
    }

    private var isCurrentSession: Bool {
        accountUID != nil && accountUID == store.currentUserProfile?.uid
            && sessionRevision == store.sessionRevision
    }

    private var authorized: Bool {
        let info = store.groupInfoByChatID[chatID] ?? groupInfo
        return isCurrentSession && !accessRevoked && info?.kind == .group
            && info?.myRole == .admin
    }

    private var isDirty: Bool {
        type != .generic || target != nil || requiredGroup != nil || expires
    }
    private var canCreate: Bool {
        !busy && (type != .targeted || target != nil)
            && (type != .membership || requiredGroup != nil)
            && (!expires || expiry > Date())
    }

    private var creationBody: CreateGroupInviteBody {
        .init(
            chatId: chatID, inviteType: type,
            targetUid: type == .targeted ? target?.uid : nil,
            requiredChatId: type == .membership ? requiredGroup?.id : nil,
            expiresAt: expires ? expiry : nil)
    }

    private func refreshExitProtection() {
        guard authorized else {
            exitGuard.unregister(owner: exitOwner)
            return
        }
        exitGuard.update(
            owner: exitOwner, isDirty: isDirty, isSubmitting: busy,
            accountID: accountUID, sessionRevision: sessionRevision)
    }

    private func load(more: Bool = false) async {
        guard isCurrentSession, !accessRevoked, !loading, !loadingMore, !busy else { return }
        let cursor = more ? nextCursor : nil
        guard !more || cursor != nil else { return }
        if more { loadingMore = true } else { loading = true }
        pageError = nil
        if !more { error = nil }
        defer {
            loading = false
            loadingMore = false
        }
        do {
            let info = try await store.groupInfo(chatID: chatID)
            guard isCurrentSession, !accessRevoked, !Task.isCancelled else { return }
            groupInfo = info
            guard authorized else {
                invites = []
                return
            }
            let page = try await store.listGroupInvites(chatID: chatID, after: cursor)
            guard authorized, !Task.isCancelled else { return }
            // An unchanged cursor must wait for explicit Retry, not loop forever.
            guard cursor == nil || page.nextCursor != cursor else {
                throw APIError.unexpectedResponse
            }
            var seen = more ? Set(invites.map(\.id)) : Set<String>()
            let rows = page.invites.filter { $0.isActive && seen.insert($0.id).inserted }
            if more { invites.append(contentsOf: rows) } else { invites = rows }
            nextCursor = page.nextCursor
        } catch is CancellationError {} catch {
            guard isCurrentSession, !accessRevoked, !Task.isCancelled else { return }
            if more {
                pageError = error.localizedDescription
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    private func create(body: CreateGroupInviteBody? = nil, destination: ChatListItem? = nil) async
    {
        guard !Task.isCancelled, authorized, !busy, body != nil || canCreate else { return }
        let body = body ?? creationBody
        if let expiry = body.expiresAt, expiry <= Date() { return }
        busy = true
        refreshExitProtection()
        error = nil
        notice = nil
        defer {
            busy = false
            if !Task.isCancelled { refreshExitProtection() }
        }
        do {
            // Confirmation precedes creation; recheck permission in case it changed while the dialog was open.
            if let destination {
                _ = try await store.groupInviteDestination(chatID: destination.id)
                guard authorized, !Task.isCancelled else { return }
            }
            let invite = try await store.createGroupInvite(body: body)
            guard authorized else { return }
            invites.removeAll { $0.id == invite.id }
            if invite.isActive { invites.insert(invite, at: 0) }
            type = .generic
            target = nil
            requiredGroup = nil
            expires = false
            expiry = initialExpiry
            if let destination {
                let attempt = rememberAttempt(invite, destination: destination)
                failedSend = attempt
                guard !Task.isCancelled else { return }
                await dispatch(attempt)
            }
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func revoke(_ invite: GroupInvite) async {
        guard !Task.isCancelled, authorized, !busy else { return }
        busy = true
        refreshExitProtection()
        error = nil
        defer {
            busy = false
            if !Task.isCancelled { refreshExitProtection() }
        }
        do {
            try await store.revokeGroupInvite(id: invite.id)
            guard authorized, !Task.isCancelled else { return }
            invites.removeAll { $0.id == invite.id }
            if failedSend?.invite.id == invite.id { failedSend = nil }
            sendAttempts = sendAttempts.filter { $0.value.invite.id != invite.id }
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func prepareSend(_ invite: GroupInvite? = nil) async {
        guard !Task.isCancelled, authorized, !busy, invite != nil || canCreate else { return }
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        do {
            let inviteType = invite?.inviteType ?? type
            let resolved: ChatListItem
            switch inviteType {
            case .targeted:
                guard let uid = invite?.targetUid ?? target?.uid else { return }
                resolved = try await store.groupInviteDestination(peerUID: uid)
            case .membership:
                guard let id = invite?.requiredChatId ?? requiredGroup?.id else { return }
                resolved = try await store.groupInviteDestination(chatID: id)
                guard resolved.kind == .group else { throw SpeakingWriteError.unavailable }
            case .generic:
                guard let destination else { return }
                resolved = try await store.groupInviteDestination(chatID: destination.id)
            }
            guard authorized, !Task.isCancelled else { return }
            sendConfirmation = .init(
                destination: resolved,
                action: invite.map { GroupInviteSendConfirmation.Action.send($0) }
                    ?? .create(creationBody))
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func prepareRetry(_ attempt: GroupInviteSendAttempt) async {
        guard authorized, !busy, !Task.isCancelled else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let resolved: ChatListItem
            if attempt.invite.inviteType == .targeted, let uid = attempt.invite.targetUid {
                resolved = try await store.groupInviteDestination(peerUID: uid)
                guard resolved.id == attempt.destination.id else {
                    throw SpeakingWriteError.unavailable
                }
            } else {
                resolved = try await store.groupInviteDestination(chatID: attempt.destination.id)
            }
            guard authorized, !Task.isCancelled else { return }
            sendConfirmation = .init(destination: resolved, action: .send(attempt.invite))
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func rememberAttempt(_ invite: GroupInvite, destination: ChatListItem)
        -> GroupInviteSendAttempt
    {
        let operation = invite.id + ":" + destination.id
        let attempt = sendAttempts[operation] ?? .init(invite: invite, destination: destination)
        sendAttempts[operation] = attempt
        return attempt
    }

    private func share(_ invite: GroupInvite, destination: ChatListItem) async {
        guard !Task.isCancelled, authorized, !busy, invite.isActive else { return }
        busy = true
        refreshExitProtection()
        error = nil
        notice = nil
        defer {
            busy = false
            if !Task.isCancelled { refreshExitProtection() }
        }
        let attempt = rememberAttempt(invite, destination: destination)
        failedSend = attempt
        await dispatch(attempt)
    }

    private func dispatch(_ attempt: GroupInviteSendAttempt) async {
        do {
            if attempt.invite.inviteType == .membership {
                guard attempt.invite.requiredChatId == attempt.destination.id,
                    attempt.destination.kind == .group
                else { throw SpeakingWriteError.unavailable }
            }
            try await store.sendGroupInvite(
                body: attempt.body,
                intendedRecipientUID: attempt.invite.inviteType == .targeted
                    ? attempt.invite.targetUid : nil)
            guard authorized, !Task.isCancelled else { return }
            sendAttempts.removeValue(forKey: attempt.invite.id + ":" + attempt.destination.id)
            if failedSend?.clientGeneratedID == attempt.clientGeneratedID { failedSend = nil }
            notice = AppLanguage.localized("Invitation card sent.")
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func copy(_ invite: GroupInvite) {
        guard authorized, !busy, let url = GroupInviteLink.url(code: invite.code) else { return }
        // SwiftUI has no clipboard-write API; the system pasteboard is required for explicit Copy on each platform.
        #if os(iOS)
            UIPasteboard.general.url = url
        #elseif os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        #endif
        notice = AppLanguage.localized("Invitation URL copied.")
    }
}

private struct GroupInviteSendConfirmation {
    enum Action {
        case create(CreateGroupInviteBody)
        case send(GroupInvite)
    }
    let destination: ChatListItem
    let action: Action
}

/// Both platforms share the same picker. Only real, relationship-authorized DMs are offered.
private struct GroupInviteDestinationPicker: View {
    @ObservedObject var store: ChatStore
    let onSelect: (ChatListItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var directChats: [ChatListItem] = []
    @State private var query = ""
    @State private var loading = false
    @State private var loaded = false
    @State private var error: String?
    @State private var pageError: String?

    private var moreAvailable: Bool {
        !store.state.savedListHasMore.isDisjoint(with: [.activeChats, .archivedChats])
    }

    var body: some View {
        List {
            Section("Groups") {
                NavigationLink {
                    GroupInviteGroupPicker(
                        store: store, title: "Groups", requiresContentWrite: true
                    ) { group in
                        onSelect(
                            .init(
                                id: group.id, name: group.name, unreadCount: 0,
                                archived: false, kind: .group))
                        dismiss()
                    }
                    .voicePlaybackHeader()
                } label: {
                    Text("Search joined groups")
                }
            }
            Section("Direct chats") {
                TextField("Search direct chats", text: $query)
                ForEach(
                    directChats.filter {
                        query.isEmpty || $0.chatDisplayName.localizedCaseInsensitiveContains(query)
                    }
                ) { chat in
                    Button(chat.chatDisplayName) {
                        onSelect(chat)
                        dismiss()
                    }
                }
                if loaded && directChats.isEmpty && !moreAvailable && error == nil
                    && pageError == nil
                {
                    Text("No eligible direct chats are available.")
                        .foregroundStyle(.secondary)
                }
                if let pageError {
                    Text(pageError).foregroundStyle(.secondary)
                    Button("Retry") { Task { await load(more: true, retry: true) } }
                        .disabled(loading)
                } else if moreAvailable {
                    Button("Load More") { Task { await load(more: true) } }
                        .disabled(loading)
                }
            }
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Retry") { Task { await load() } }.disabled(loading)
            }
            if loading { ProgressView() }
        }
        .navigationTitle("Invitation destination")
        .disabled(loading)
        .task { await load() }
    }

    private func load(more: Bool = false, retry: Bool = false) async {
        guard !loading, !more || retry || pageError == nil else { return }
        let revision = store.sessionRevision
        let uid = store.currentUserProfile?.uid
        loading = true
        if more {
            pageError = nil
        } else {
            error = nil
            pageError = nil
        }
        defer { loading = false }
        if more {
            // Retry only failed cursors: a successful projection must not advance
            // another page merely because the other projection failed.
            let retryActive = !retry || store.state.savedListPagePhases[.activeChats] == .failed
            let retryArchived = !retry || store.state.savedListPagePhases[.archivedChats] == .failed
            if retryActive {
                await store.loadMoreSavedConversations(
                    chats: true, threads: false, archived: false, retry: retry)
            }
            guard !Task.isCancelled else { return }
            if retryArchived {
                await store.loadMoreSavedConversations(
                    chats: true, threads: false, archived: true, retry: retry)
            }
        } else {
            await store.refreshActiveChats()
            guard !Task.isCancelled else { return }
            await store.refreshArchivedChats()
        }
        guard revision == store.sessionRevision, uid == store.currentUserProfile?.uid,
            !Task.isCancelled
        else { return }
        if more,
            store.state.savedListPagePhases[.activeChats] == .failed
                || store.state.savedListPagePhases[.archivedChats] == .failed
        {
            pageError = AppLanguage.localized("Could not load more conversations")
        }
        do {
            guard
                more
                    || (!store.state.chatListRefreshFailed
                        && !store.state.archivedChatListRefreshFailed)
            else {
                throw APIError.unavailable
            }
            var seen = Set<String>()
            var eligible: [ChatListItem] = []
            for chat in store.state.chats + store.state.archivedChats
            where chat.kind == .dm && seen.insert(chat.id).inserted {
                do {
                    let resolved = try await store.groupInviteDestination(chatID: chat.id)
                    guard !Task.isCancelled, revision == store.sessionRevision,
                        uid == store.currentUserProfile?.uid
                    else { return }
                    eligible.append(resolved)
                } catch is GroupInviteDeliveryError {
                    continue
                } catch is SpeakingWriteError {
                    continue
                }
            }
            directChats = eligible
            loaded = true
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, revision == store.sessionRevision else { return }
            if more {
                pageError = error.localizedDescription
            } else {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct GroupInviteUserPicker: View {
    let store: ChatStore
    let onSelect: (MemberSummary) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var members: [MemberSummary] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        List {
            TextField("Search users", text: $query).onSubmit { Task { await search() } }
            Button("Search") { Task { await search() } }.disabled(
                loading || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if loading { ProgressView() }
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(members, id: \.uid) { member in
                Button(member.username ?? String(member.uid)) {
                    onSelect(member)
                    dismiss()
                }
            }
        }
        .navigationTitle("Recipient")
    }
    private func search() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            members = try await store.searchUsers(query: query).members
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
}

private struct GroupInviteGroupPicker: View {
    @ObservedObject var store: ChatStore
    let title: LocalizedStringKey
    var requiresContentWrite = false
    let onSelect: (SocialGroupSummary) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var submittedQuery = ""
    @State private var groups: [SocialGroupSummary] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?
    @State private var loaded = false

    private var groupChatWriteRestricted: Bool {
        requiresContentWrite && store.currentUserProfile?.groupChatWriteRestricted == true
    }

    var body: some View {
        List {
            if groupChatWriteRestricted {
                Text("Your user group cannot post in group chats.")
                    .foregroundStyle(.secondary)
            }
            TextField("Search joined groups", text: $query).onSubmit {
                Task { await load(more: false) }
            }
            Button("Search") { Task { await load(more: false) } }.disabled(loading)
            if let error { Text(error).foregroundStyle(.red) }
            if loaded, query.trimmingCharacters(in: .whitespacesAndNewlines) != submittedQuery {
                Text(
                    submittedQuery.isEmpty
                        ? "Showing all joined groups. Submit Search to apply your changes."
                        : "Showing results for “\(submittedQuery)”. Submit Search to apply your changes."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            if loaded && groups.isEmpty { Text("No matching joined groups") }
            ForEach(groups) { group in
                Button(group.name) {
                    guard !groupChatWriteRestricted else { return }
                    onSelect(group)
                    dismiss()
                }
                .disabled(groupChatWriteRestricted)
            }
            if cursor != nil {
                Button("Load more") { Task { await load(more: true) } }.disabled(loading)
            }
            if loading { ProgressView() }
        }
        .navigationTitle(title)
        .task { await load(more: false) }
    }
    private func load(more: Bool) async {
        guard !loading else { return }
        let requestedQuery =
            more ? submittedQuery : query.trimmingCharacters(in: .whitespacesAndNewlines)
        loading = true
        error = nil
        defer { loading = false }
        do {
            let page = try await store.searchJoinedGroups(
                query: requestedQuery, after: more ? cursor : nil)
            groups =
                more
                ? groups
                    + page.groups.filter { candidate in !groups.contains { $0.id == candidate.id } }
                : page.groups
            cursor = page.nextCursor
            submittedQuery = requestedQuery
            loaded = true
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
}
