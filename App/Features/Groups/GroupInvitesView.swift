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
    @ObservedObject private var inbox: JoinRequestInbox
    @State private var pending = false
    @State private var openingEditor: Bool
    @State private var firstDraft = false
    @State private var presentingPage = false
    @State private var selected: GroupInvite?
    @State private var draft = GroupInvitationDraft()
    @State private var medals: GroupInviteMedalCatalog?
    @State private var destination: ChatListItem?
    @State private var revoking: GroupInvite?
    @State private var revoked = false
    @State private var error: String?
    @State private var notice: String?
    @State private var sendAttempts: [String: GroupInviteSendAttempt] = [:]
    @State private var failedSend: GroupInviteSendAttempt?
    @State private var sendConfirmation: GroupInviteSendConfirmation?
    @State private var operationTask: Task<Void, Never>?

    init(
        store: ChatStore, exitGuard: FormExitGuard, exitOwner: UUID,
        chatID: String, startCreating: Bool = false, onBack: @escaping () -> Void
    ) {
        self.store = store
        self.exitGuard = exitGuard
        self.exitOwner = exitOwner
        self.chatID = chatID
        self.onBack = onBack
        _groupInfo = State(initialValue: store.groupInfoByChatID[chatID])
        _accountUID = State(initialValue: store.currentUserProfile?.uid)
        _sessionRevision = State(initialValue: store.sessionRevision)
        _openingEditor = State(initialValue: startCreating)
        inbox = store.joinRequestInbox
    }

    var body: some View {
        VStack(spacing: 0) {
            if authorized {
                Picker("Invitations", selection: $pending) {
                    Text("Links").tag(false)
                    let count = inbox.count(for: chatID)
                    if count > 0 {
                        Text("Pending (\(count))").tag(true)
                    } else {
                        Text("Pending").tag(true)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            if pending && authorized {
                GroupInviteReviewView(store: store, chatID: chatID)
            } else {
                links
            }
        }
        .navigationDestination(isPresented: $presentingPage) {
            page.voicePlaybackHeader()
                .navigationBarBackButtonHidden(authorized && selected == nil)
        }
        .onChange(of: presentingPage) { _, presented in
            if !presented {
                exitGuard.unregister(owner: exitOwner)
                draft.reset()
                selected = nil
                revoked = false
                destination = nil
                error = nil
                notice = nil
                sendConfirmation = nil
                revoking = nil
            }
        }
        .task(id: chatID) {
            guard !presentingPage else { return }
            if openingEditor && authorized {
                openingEditor = false
                firstDraft = true
                presentingPage = true
                return
            }
            await load()
            if openingEditor && authorized && !Task.isCancelled {
                openingEditor = false
                firstDraft = true
                presentingPage = true
            }
        }
        .task(id: needsMedalNames) {
            guard needsMedalNames else { return }
            if let catalog = try? await store.inviteMedals(chatID: chatID), authorized {
                medals = GroupInviteMedalCatalog(catalog)
            }
        }
        .onChange(of: authorized) { _, allowed in
            if !allowed {
                accessRevoked = true
                presentingPage = false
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
            presentingPage = false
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
    }

    private var links: some View {
        Form {
            if let error {
                Section {
                    Text(error).foregroundStyle(.red)
                    Button("Refresh") { Task { await load() } }
                }
            }
            if authorized {
                Button {
                    presentingPage = true
                } label: {
                    Label("Create invitation", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityLabel("Create invitation")
                .accessibilityIdentifier("group-invite-new")
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                if !invites.isEmpty {
                    Section("Active links") {
                        ForEach(invites) { invite in
                            Button {
                                selected = invite
                                presentingPage = true
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        GroupInviteSummary(
                                            invite: invite, medalNames: medals?.names ?? [:])
                                        if !invite.requiresApproval {
                                            Text("Direct join").font(.caption).foregroundStyle(
                                                .secondary)
                                        }
                                        expiryLabel(invite).font(.caption).foregroundStyle(
                                            .secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if !loading && error == nil && nextCursor == nil {
                    Text("No active invitations. Create a link to invite people.")
                        .foregroundStyle(.secondary)
                }
                if loadingMore {
                    ProgressView("Loading invitations…")
                } else if let pageError {
                    Text(pageError).foregroundStyle(.secondary)
                    Button("Retry") { Task { await load(more: true) } }
                } else if nextCursor != nil {
                    Button("Load More") { Task { await load(more: true) } }
                }
            } else if !loading && error == nil {
                Text("Only group administrators can manage invitations.")
            }
            if loading { ProgressView("Loading invitations…") }
        }
        .formStyle(.grouped)
        .disabled(loading || loadingMore || !isCurrentSession)
    }

    @ViewBuilder private func expiryLabel(_ invite: GroupInvite) -> some View {
        if let date = invite.expiresAt {
            Text("Expires \(date.formatted())")
        } else {
            Text("Never expires")
        }
    }

    private var page: some View {
        Group {
            if !authorized {
                Text("Only group administrators can manage invitations.")
            } else if let invite = selected {
                details(invite)
                    .modifier(GroupPanelNavigation(title: "Invitation details"))
            } else {
                editor
            }
        }
        .formStyle(.grouped)
        .disabled(busy || !isCurrentSession)
        .onChange(of: draft.isDirty, initial: true) { _, _ in refreshExitProtection() }
        .onChange(of: busy) { _, _ in refreshExitProtection() }
        .onDisappear {
            operationTask?.cancel()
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
        .sheet(item: $sendConfirmation) { confirmation in
            NavigationStack {
                Form {
                    Section("Send to") {
                        let chat = confirmation.destination
                        HStack {
                            AvatarView(
                                url: (chat.peer?.avatarUrl ?? chat.avatar).flatMap(
                                    URL.init(string:)),
                                displayName: chat.chatDisplayName, diameter: 40)
                            Text(chat.chatDisplayName)
                        }
                    }
                    Section("Preview") {
                        if let groupInfo {
                            let name = groupInfo.name ?? AppLanguage.localized("Group")
                            HStack {
                                AvatarView(
                                    url: groupInfo.avatar.flatMap(URL.init(string:)),
                                    displayName: name, diameter: 40)
                                Text(name).font(.headline)
                            }
                        }
                        GroupInviteSummary(
                            invite: confirmation.invite, medalNames: medals?.names ?? [:])
                        expiryLabel(confirmation.invite)
                    }
                }
                .formStyle(.grouped)
                .navigationTitle("Send invite card")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { sendConfirmation = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send card") {
                            sendConfirmation = nil
                            operationTask = Task {
                                await share(
                                    confirmation.invite, destination: confirmation.destination)
                            }
                        }
                        .disabled(!authorized || !confirmation.invite.isActive)
                    }
                }
            }
            #if os(macOS)
                .frame(minWidth: 360, idealWidth: 420, minHeight: 360, idealHeight: 480)
            #endif
        }
    }

    private var editor: some View {
        Form {
            feedback
            Section {
                Picker("Who can join", selection: $draft.type) {
                    Text("Anyone with the link").tag(GroupInviteType.generic)
                    Text("Specific user").tag(GroupInviteType.targeted)
                }
                if draft.type == .targeted {
                    NavigationLink {
                        GroupInviteUserPicker(store: store) {
                            guard authorized, !busy else { return }
                            draft.target = $0
                        }
                        .modifier(GroupPanelNavigation(title: "Choose recipient"))
                        .voicePlaybackHeader()
                    } label: {
                        if let target = draft.target {
                            let name = target.username ?? String(target.uid)
                            HStack {
                                AvatarView(
                                    url: target.avatarUrl.flatMap(URL.init(string:)),
                                    displayName: name, diameter: 36)
                                VStack(alignment: .leading) {
                                    Text(name)
                                    Text("UID \(target.uid)").font(.caption).foregroundStyle(
                                        .secondary)
                                }
                            }
                        } else {
                            Text("Choose recipient")
                        }
                    }
                }
            } header: {
                if let name = groupInfo?.name { Text(name) }
            } footer: {
                if draft.type == .targeted {
                    Text(
                        "Only the selected person can join. Creating the link won’t send a message."
                    )
                }
            }
            if draft.type == .generic {
                Section {
                    GroupInviteRulesEditor(
                        store: store, chatID: chatID, rules: $draft.rules, catalog: $medals)
                }
            }
            Section {
                ForEach(InviteLifetime.allCases, id: \.self) { option in
                    Button {
                        draft.lifetime = option
                    } label: {
                        HStack {
                            Text(option.title)
                            Spacer()
                            if draft.lifetime == option {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(draft.lifetime == option ? .isSelected : [])
                    .accessibilityIdentifier("group-invite-expiry-" + option.rawValue)
                }
                if draft.lifetime == .custom {
                    DatePicker("Expires", selection: $draft.expiry, in: Date()...)
                }
            } header: {
                Text("Valid for")
            } footer: {
                switch draft.lifetime {
                case .day: Text("Expires one day after creation.")
                case .week: Text("Expires seven days after creation.")
                case .custom: Text("Expires \(draft.expiry.formatted())")
                case .never:
                    Label(
                        "This link stays active until revoked.",
                        systemImage: "exclamationmark.triangle")
                }
            }
        }
        #if os(iOS)
            .formBackProtection(exitGuard, onBack: cancelDraft)
            .navigationTitle("New invitation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { cancelButton }
                ToolbarItem(placement: .confirmationAction) { createButton }
            }
        #else
            // The inspector shares its window toolbar with the conversation sidebar.
            // Keep draft controls in this panel so actions cannot appear above unrelated chats.
            .modifier(GroupInfoRootNavigation(hidesModalToolbar: true))
            .safeAreaInset(edge: .top) {
                HStack {
                    cancelButton
                    Spacer()
                    Text("New invitation").font(.headline)
                    Spacer()
                    createButton.buttonStyle(.borderedProminent)
                }.padding(12)
            }
        #endif
    }

    private func cancelDraft() {
        if firstDraft { onBack() } else { presentingPage = false }
    }

    private var cancelButton: some View {
        Button("Cancel") {
            exitGuard.requestExit(cancelDraft)
        }.keyboardShortcut(.cancelAction)
    }

    private var createButton: some View {
        Button("Create link") {
            operationTask = Task { await create() }
        }
        .disabled(!draft.canCreate)
        .accessibilityIdentifier("group-invite-create")
    }

    @ViewBuilder private var feedback: some View {
        if busy { ProgressView() }
        if let error { Text(error).foregroundStyle(.red) }
        if let notice { Text(notice).foregroundStyle(.secondary) }
    }

    private func details(_ invite: GroupInvite) -> some View {
        Form {
            feedback
            Section {
                if let groupInfo {
                    VStack(spacing: 8) {
                        let name = groupInfo.name ?? AppLanguage.localized("Group")
                        AvatarView(
                            url: groupInfo.avatar.flatMap(URL.init(string:)), displayName: name,
                            diameter: 64)
                        Text(name).font(.headline)
                    }.frame(maxWidth: .infinity)
                }
                GroupInviteSummary(invite: invite, medalNames: medals?.names ?? [:])
                if !invite.requiresApproval { Text("Direct join") }
                if revoked { Text("Revoked") } else { expiryLabel(invite) }
            }
            if invite.isActive && !revoked {
                Section {
                    HStack {
                        Text("Invite code")
                        Spacer()
                        Text(invite.code).monospaced().textSelection(.enabled)
                        Button {
                            copy(invite, codeOnly: true)
                        } label: {
                            Label("Copy invite code", systemImage: "doc.on.doc")
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 32, minHeight: 32)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy invite code")
                    }
                    Button {
                        copy(invite)
                    } label: {
                        Label("Copy link", systemImage: "link")
                    }
                    if invite.inviteType == .generic && invite.requiredChatId == nil {
                        NavigationLink {
                            GroupInviteDestinationPicker(store: store) {
                                guard authorized, !busy else { return }
                                destination = $0
                            }
                            .modifier(GroupPanelNavigation(title: "Invitation destination"))
                            .voicePlaybackHeader()
                        } label: {
                            if let destination {
                                LabeledContent("Send to", value: destination.chatDisplayName)
                            } else {
                                Text("Choose destination chat")
                            }
                        }
                    }
                    Button {
                        operationTask = Task { await prepareSend(invite) }
                    } label: {
                        Label("Send invite card", systemImage: "paperplane")
                    }
                    .disabled(
                        invite.inviteType == .generic && invite.requiredChatId == nil
                            && destination == nil)
                }
                if let failedSend, failedSend.invite.id == invite.id {
                    Section {
                        Text(
                            "Invitation created. The card has not been confirmed sent. Retry without creating another invitation."
                        )
                        Button("Retry sending card") {
                            operationTask = Task { await prepareRetry(failedSend) }
                        }
                    }
                }
                Section {
                    Button("Revoke", role: .destructive) { revoking = invite }
                }
            } else {
                Text("This invitation is no longer active.")
                Button("Create invitation") {
                    selected = nil
                    revoked = false
                    destination = nil
                    notice = nil
                    error = nil
                }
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

    private var needsMedalNames: Bool {
        authorized && medals == nil && invites.contains { $0.requirement?.includesMedals == true }
    }

    private func refreshExitProtection() {
        guard authorized else {
            exitGuard.unregister(owner: exitOwner)
            return
        }
        exitGuard.update(
            owner: exitOwner, isDirty: draft.isDirty, isSubmitting: busy,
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

    private func create() async {
        guard !Task.isCancelled, authorized, !busy, draft.canCreate else { return }
        busy = true
        refreshExitProtection()
        error = nil
        notice = nil
        defer {
            busy = false
            if !Task.isCancelled { refreshExitProtection() }
        }
        do {
            let invite = try await draft.create(store: store, chatID: chatID)
            guard authorized, !Task.isCancelled else { return }
            invites.removeAll { $0.id == invite.id }
            if invite.isActive { invites.insert(invite, at: 0) }
            firstDraft = false
            selected = invite
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = AppLanguage.localized(
                "Could not create the invitation. Check the details and try again.")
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
            try await store.revokeGroupInvite(id: invite.id, chatID: chatID)
            guard authorized, !Task.isCancelled else { return }
            invites.removeAll { $0.id == invite.id }
            revoked = true
            notice = nil
            if failedSend?.invite.id == invite.id { failedSend = nil }
            sendAttempts = sendAttempts.filter { $0.value.invite.id != invite.id }
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func prepareSend(_ invite: GroupInvite) async {
        guard !Task.isCancelled, authorized, !busy, invite.isActive else { return }
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        do {
            let resolved: ChatListItem
            switch invite.inviteType {
            case .targeted:
                guard let uid = invite.targetUid else { throw SpeakingWriteError.unavailable }
                resolved = try await store.groupInviteDestination(peerUID: uid)
            case .generic:
                if let id = invite.requiredChatId {
                    resolved = try await store.groupInviteDestination(chatID: id)
                    guard resolved.kind == .group else { throw SpeakingWriteError.unavailable }
                } else {
                    guard let destination else { return }
                    resolved = try await store.groupInviteDestination(chatID: destination.id)
                }
            }
            guard authorized, !Task.isCancelled else { return }
            sendConfirmation = .init(destination: resolved, invite: invite)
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
            sendConfirmation = .init(destination: resolved, invite: attempt.invite)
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
            if let required = attempt.invite.requiredChatId {
                guard required == attempt.destination.id,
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

    private func copy(_ invite: GroupInvite, codeOnly: Bool = false) {
        guard authorized, !busy, invite.isActive, let url = GroupInviteLink.url(code: invite.code)
        else { return }
        // SwiftUI has no clipboard-write API. Preserve the URL pasteboard type for links on iOS.
        #if os(iOS)
            if codeOnly {
                UIPasteboard.general.string = invite.code
            } else {
                UIPasteboard.general.url = url
            }
        #elseif os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(
                codeOnly ? invite.code : url.absoluteString, forType: .string)
        #endif
        notice =
            codeOnly
            ? AppLanguage.localized("Code copied") : AppLanguage.localized("Invitation URL copied.")
    }
}

@MainActor
@Observable
final class GroupInvitationDraft {
    var type = GroupInviteType.generic
    var target: MemberSummary?
    var rules = GroupInviteRules()
    var lifetime = InviteLifetime.week
    var expiry = Date().addingTimeInterval(7 * 86_400)

    var isDirty: Bool {
        type != .generic || target != nil || rules.isDirty || lifetime != .week
    }
    var canCreate: Bool {
        (type == .targeted ? target != nil : rules.isValid)
            && (lifetime != .custom || expiry > Date())
    }

    func create(store: ChatStore, chatID: String) async throws -> GroupInvite {
        guard canCreate else { throw APIError.unavailable }
        let body = CreateGroupInviteBody(
            chatId: chatID, inviteType: type,
            targetUid: type == .targeted ? target?.uid : nil,
            requirement: type == .generic ? rules.requirement : nil,
            requiresApproval: type == .generic && rules.approval,
            approvalQuestion: type == .generic ? rules.approvalQuestion : nil,
            expiresAt: lifetime.endDate(from: Date(), custom: expiry))
        let invite = try await store.createGroupInvite(body: body)
        try Task.checkCancellation()
        reset()
        return invite
    }

    func reset() {
        type = .generic
        target = nil
        rules = GroupInviteRules()
        lifetime = .week
        expiry = Date().addingTimeInterval(7 * 86_400)
    }

}

enum InviteLifetime: String, CaseIterable {
    case day, week, custom, never
    var title: LocalizedStringKey {
        switch self {
        case .day: "1 day"
        case .week: "7 days"
        case .custom: "Custom date"
        case .never: "Never expires"
        }
    }
    func endDate(from creation: Date, custom: Date) -> Date? {
        switch self {
        case .day: creation.addingTimeInterval(86_400)
        case .week: creation.addingTimeInterval(7 * 86_400)
        case .custom: custom
        case .never: nil
        }
    }
}

private struct GroupInviteSendConfirmation: Identifiable {
    let id = UUID()
    let destination: ChatListItem
    let invite: GroupInvite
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
    @ObservedObject var store: ChatStore
    let onSelect: (MemberSummary) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var members: [MemberSummary] = []
    @State private var loading = false
    @State private var failed = false
    @State private var retry = 0

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var recent: [MemberSummary] {
        var seen = Set<Int32>()
        return (store.state.chats + store.state.archivedChats)
            .sorted { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) }
            .compactMap { chat in
                guard chat.kind == .dm, let peer = chat.peer,
                    peer.uid != store.currentUserProfile?.uid, seen.insert(peer.uid).inserted
                else { return nil }
                return peer
            }
    }

    var body: some View {
        List {
            TextField("Search users", text: $query)
                .autocorrectionDisabled()
            if term.isEmpty {
                Section("Recent conversations") { rows(recent) }
            } else if loading {
                ProgressView()
            } else if failed {
                Button("Retry") { retry += 1 }
            } else if members.isEmpty {
                Text("No matches. Try another name or a numeric UID.")
            } else {
                Section("People") { rows(members) }
            }
        }
        .task(id: SearchID(term: term, retry: retry)) {
            let requested = term
            loading = !requested.isEmpty
            failed = false
            members = []
            guard !requested.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                let result = try await store.searchUsers(query: requested)
                try Task.checkCancellation()
                members = result.members.filter { $0.uid != store.currentUserProfile?.uid }
            } catch is CancellationError { return } catch { if !Task.isCancelled { failed = true } }
            if !Task.isCancelled { loading = false }
        }
    }

    private struct SearchID: Equatable {
        let term: String
        let retry: Int
    }

    private func rows(_ users: [MemberSummary]) -> some View {
        ForEach(users, id: \.uid) { member in
            Button {
                onSelect(member)
                dismiss()
            } label: {
                HStack {
                    let name = member.username ?? String(member.uid)
                    AvatarView(
                        url: member.avatarUrl.flatMap(URL.init(string:)), displayName: name,
                        diameter: 36)
                    VStack(alignment: .leading) {
                        Text(name)
                        Text("UID \(member.uid)").font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
}

struct GroupInviteGroupPicker: View {
    @ObservedObject var store: ChatStore
    let title: LocalizedStringKey
    var requiresContentWrite = false
    var excluding: String?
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
                .disabled(groupChatWriteRestricted || group.id == excluding)
            }
            if cursor != nil {
                Button("Load more") { Task { await load(more: true) } }.disabled(loading)
            }
            if loading { ProgressView() }
        }
        .modifier(GroupPanelNavigation(title: title))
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
