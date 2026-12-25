import ChahuaAPI
import Combine
import SwiftUI

/// Keep observing while the management page covers its profile. Removal pops
/// just that page, leaving the original profile and its presenter intact.
@MainActor
private final class ProfileGroupMembership: ObservableObject {
    @Published private(set) var member: MemberResponse?
    @Published var presented = false
    let chatID: String
    private let uid: Int32
    private let store: ChatStore
    private let account: Int32
    private let session: Int
    private var observers = Set<AnyCancellable>()
    private var readRevision = 0

    init(store: ChatStore, chatID: String, uid: Int32, account: Int32) {
        self.store = store
        self.chatID = chatID
        self.uid = uid
        self.account = account
        session = store.sessionRevision
        store.groupMemberChanges.sink { [weak self] change in
            guard let self, change.chatID == chatID, change.uid == uid else { return }
            if let updated = change.member {
                if let member = self.member { self.member = member.applying(updated) }
            } else {
                self.clear()
            }
        }.store(in: &observers)
        store.$groupInfoByChatID.map { $0[chatID]?.myRole }.removeDuplicates()
            .sink { [weak self] role in
                if role != .admin { self?.clear() }
            }.store(in: &observers)
        store.$sessionRevision.dropFirst().sink { [weak self] _ in self?.clear() }.store(
            in: &observers)
        store.$state.map(\.realtimeStatus).removeDuplicates().dropFirst()
            .sink { [weak self] status in
                if status == .connected { Task { await self?.refresh() } }
            }.store(in: &observers)
    }

    var eligible: Bool {
        guard let info = store.groupInfoByChatID[chatID] else { return false }
        return uid != account && account == store.currentUserProfile?.uid
            && session == store.sessionRevision
            && info.kind == .group && info.myRole == .admin
    }

    private func clear() {
        readRevision &+= 1
        presented = false
        member = nil
    }

    func refresh() async {
        guard store.sessionRevision == session, store.currentUserProfile?.uid == account,
            uid != account
        else {
            clear()
            return
        }
        if store.groupInfoByChatID[chatID]?.myRole == nil {
            clear()
            // An account-local hint allows checking the role, never showing controls.
            if store.joinRequestInbox.mayManage(chatID) {
                _ = try? await store.groupInfo(chatID: chatID)
            }
            return
        }
        guard eligible else {
            clear()
            return
        }
        readRevision &+= 1
        let revision = readRevision
        do {
            if !store.hasCurrentGroupWriteInfo(chatID: chatID) {
                _ = try await store.groupInfo(chatID: chatID)
                guard eligible, revision == readRevision, !Task.isCancelled else { return }
            }
            let result = try await store.profileMember(chatID: chatID, uid: uid)
            guard !Task.isCancelled, revision == readRevision, eligible else { return }
            guard let result else {
                clear()
                return
            }
            member = result
        } catch {
            // A failed probe must not block the rest of the profile. Server
            // denials also revoke the role in ChatStore, unlike a transport loss.
            if !eligible { clear() }
        }
    }
}

struct ProfileMemberManagementLink: View {
    @ObservedObject var store: ChatStore
    @StateObject private var membership: ProfileGroupMembership
    @Environment(\.scenePhase) private var scenePhase

    // SwiftUI resolves pushed destinations outside the profile’s local environment.
    // Give each page the profile owner's Close action, even over a group inspector.
    let onClose: (() -> Void)?

    init(store: ChatStore, chatID: String, uid: Int32, account: Int32, onClose: (() -> Void)?) {
        self.store = store
        self.onClose = onClose
        _membership = StateObject(
            wrappedValue: ProfileGroupMembership(
                store: store, chatID: chatID, uid: uid, account: account))
    }

    var body: some View {
        VStack(spacing: 0) {
            if membership.eligible, membership.member != nil {
                Button {
                    membership.presented = true
                } label: {
                    HStack {
                        Label("Manage Member", systemImage: "person.badge.key")
                        Spacer()
                        Text(store.groupInfoByChatID[membership.chatID]?.name ?? membership.chatID)
                            .lineLimit(1).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(
                        ChahuaTheme.secondaryBackground, in: RoundedRectangle(cornerRadius: 12)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("profile-manage-member")
            }
        }
        .task(id: store.groupInfoByChatID[membership.chatID]?.myRole) { await membership.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await membership.refresh() } }
        }
        .navigationDestination(isPresented: $membership.presented) {
            ProfileMemberManagement(store: store, membership: membership, onClose: onClose)
                .modifier(GroupPanelNavigation(title: "Manage Member"))
                .environment(\.closeGroupPanel, onClose)
                .voicePlaybackHeader()
        }
    }
}

private struct ProfileMemberManagement: View {
    @ObservedObject var store: ChatStore
    @ObservedObject var membership: ProfileGroupMembership
    let onClose: (() -> Void)?
    @State private var pending: Action?
    @State private var busy = false
    @State private var failure: String?
    @State private var recall: MemberMessageRecall?
    @State private var showsSpeaking = false

    private enum Action: Equatable {
        case promote, demote
        case remove(MemberMessageRecall?)
        case speaking(SpeakingMode)

        var title: LocalizedStringKey {
            switch self {
            case .promote: "Promote member"
            case .demote: "Demote member"
            case .remove: "Remove member"
            case .speaking: "Speaking permissions"
            }
        }

        func prompt(_ name: String) -> String {
            switch self {
            case .promote: AppLanguage.localized("Promote \(name) to admin?")
            case .demote: AppLanguage.localized("Demote \(name) to member?")
            case .remove(nil): AppLanguage.localized("Remove \(name) from this group?")
            case .remove(.last24Hours):
                AppLanguage.localized(
                    "Remove \(name) and recall their messages from the last 24 hours in this group?"
                )
            case .remove(.all):
                AppLanguage.localized("Remove \(name) and recall all their messages in this group?")
            case .speaking(let mode): mode.localizedTitle
            }
        }
    }

    var body: some View {
        Form {
            if membership.eligible, let member = membership.member {
                Section {
                    let name = member.username ?? AppLanguage.localized("User \(member.uid)")
                    HStack {
                        AvatarView(
                            url: member.avatarUrl.flatMap(URL.init(string:)), displayName: name)
                        VStack(alignment: .leading) {
                            Text(name).font(.headline)
                            Text(
                                store.groupInfoByChatID[membership.chatID]?.name
                                    ?? membership.chatID
                            )
                            .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(member.role == .admin ? LocalizedStringKey("Admin") : "Member")
                    }
                    if member.role == .member, let mode = member.speakingMode {
                        Button {
                            showsSpeaking = true
                        } label: {
                            HStack {
                                LabeledContent("Speaking permissions", value: mode.localizedTitle)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(
                                    .secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section {
                    Button(
                        member.role == .admin
                            ? LocalizedStringKey("Demote to member") : "Promote to admin"
                    ) {
                        pending = member.role == .admin ? .demote : .promote
                    }
                    .accessibilityIdentifier("group-member-\(member.uid)-toggle-role")
                } footer: {
                    Text(
                        "Admins are exempt from speaking restrictions. Promotion clears personal restrictions."
                    )
                }
                Section {
                    Picker("Message recall", selection: $recall) {
                        Text("Keep messages").tag(MemberMessageRecall?.none)
                        Text("Recall last 24 hours").tag(MemberMessageRecall?.some(.last24Hours))
                        Text("Recall all messages").tag(MemberMessageRecall?.some(.all))
                    }
                    Button("Remove from group", role: .destructive) { pending = .remove(recall) }
                        .accessibilityIdentifier("group-member-\(member.uid)-remove")
                }
                if busy { ProgressView() }
            }
        }
        .formStyle(.grouped)
        .disabled(busy || !membership.eligible)
        .navigationDestination(isPresented: $showsSpeaking) { speakingPage }
        .onChange(of: membership.member?.role) { _, _ in
            pending = nil
            recall = nil
            showsSpeaking = false
        }
        .confirmationDialog(
            pending?.title ?? "Confirm member action",
            isPresented: Binding(
                get: { pending != nil },
                set: {
                    if !$0 {
                        pending = nil
                        recall = nil
                    }
                }),
            titleVisibility: .visible, presenting: pending
        ) { action in
            if let member = membership.member {
                Button(action.title, role: .destructive) { perform(action, member: member) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            if let member = membership.member {
                Text(action.prompt(member.username ?? AppLanguage.localized("User \(member.uid)")))
            }
        }
        .alert(
            "Couldn’t update member",
            isPresented: Binding(
                get: { !showsSpeaking && failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private var speakingPage: some View {
        Form {
            if membership.eligible, let member = membership.member, member.role == .member,
                let mode = member.speakingMode
            {
                Section {
                    ForEach(SpeakingMode.allCases, id: \.self) { choice in
                        GroupPolicyChoice(title: choice.localizedTitle, selected: mode == choice) {
                            perform(.speaking(choice), member: member)
                        }
                        .accessibilityIdentifier(
                            "group-member-\(member.uid)-speaking-\(choice.rawValue)")
                    }
                } footer: {
                    Text(
                        "Group and personal restrictions use the stricter setting. Admins are exempt."
                    )
                }
                if let group = store.groupInfoByChatID[membership.chatID]?.speakingMode,
                    let effective = store.effectiveSpeakingMode(
                        group: group, personal: mode, role: member.role)
                {
                    LabeledContent("Group setting", value: group.localizedTitle)
                    LabeledContent("Effective permissions", value: effective.localizedTitle)
                }
                if busy { ProgressView() }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .modifier(GroupPanelNavigation(title: "Speaking permissions"))
        .environment(\.closeGroupPanel, onClose)
        .voicePlaybackHeader()
        .onDisappear { failure = nil }
    }

    private func perform(_ action: Action, member: MemberResponse) {
        guard membership.eligible, membership.presented, membership.member == member, !busy else {
            return
        }
        failure = nil
        busy = true
        Task {
            defer { busy = false }
            guard membership.eligible, membership.presented, membership.member == member else {
                return
            }
            let chatID = membership.chatID
            do {
                switch action {
                case .promote, .demote:
                    _ = try await store.updateGroupMemberRole(
                        chatID: chatID, uid: member.uid,
                        role: action == .promote ? .admin : .member)
                case .remove(let scope):
                    try await store.removeGroupMember(
                        chatID: chatID, uid: member.uid, deleteMessages: scope)
                case .speaking(let mode):
                    guard member.role == .member else { return }
                    _ = try await store.updateMemberSpeakingMode(
                        chatID: chatID, uid: member.uid, speakingMode: mode)
                }
            } catch is CancellationError {} catch {
                failure = error.localizedDescription
                await membership.refresh()
            }
        }
    }
}
