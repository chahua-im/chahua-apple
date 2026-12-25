import ChahuaAPI
import SwiftUI

struct GroupManagementView: View {
    let chatID: String
    @ObservedObject var store: ChatStore
    @ObservedObject var exitGuard: FormExitGuard
    @State private var editing = false
    @State private var editingOwner = UUID()
    @State private var inviting = false
    @State private var invitingOwner = UUID()

    private var group: GroupInfoResponse? {
        guard let info = store.groupInfoByChatID[chatID], info.kind == .group, info.myRole == .admin
        else { return nil }
        return info
    }

    var body: some View {
        Form {
            if let group {
                Section {
                    Button {
                        editingOwner = UUID()
                        editing = true
                    } label: {
                        Label("Edit Group", systemImage: "pencil")
                    }
                    .accessibilityIdentifier("group-edit-button")
                }
                Section {
                    Button {
                        invitingOwner = UUID()
                        inviting = true
                    } label: {
                        Label("Manage Invitations", systemImage: "link.badge.plus")
                    }
                    GroupInviteReviewLink(store: store, chatID: chatID)
                }
                Section {
                    if let visibility = group.membershipMessagePolicy?.visibility {
                        NavigationLink {
                            GroupPolicyView(chatID: chatID, store: store, policy: .membership)
                        } label: {
                            LabeledContent {
                                Text(visibility.localizedTitle)
                            } label: {
                                Label("Membership messages", systemImage: "person.2")
                            }
                        }
                    } else {
                        Text("Membership message policy is unavailable.").foregroundStyle(
                            .secondary)
                    }
                    if let mode = group.speakingMode {
                        NavigationLink {
                            GroupPolicyView(chatID: chatID, store: store, policy: .speaking)
                        } label: {
                            LabeledContent {
                                Text(mode.localizedTitle)
                            } label: {
                                Label("Speaking permissions", systemImage: "bubble.left")
                            }
                        }
                    } else {
                        Text("Speaking permissions are unavailable.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Group Management")
        .navigationDestination(isPresented: $editing) {
            if let group {
                GroupEditingView(
                    store: store, exitGuard: exitGuard, exitOwner: editingOwner,
                    info: group, onBack: { editing = false }
                )
                .modifier(GroupInfoDestinationNavigation())
                .voicePlaybackHeader()
            }
        }
        .navigationDestination(isPresented: $inviting) {
            if group != nil {
                GroupInvitesView(
                    store: store, exitGuard: exitGuard, exitOwner: invitingOwner,
                    chatID: chatID, onBack: { inviting = false }
                )
                .formStyle(.grouped)
                .modifier(GroupInfoDestinationNavigation())
                .voicePlaybackHeader()
            }
        }
        .onChange(of: editing) { _, shown in
            if !shown { exitGuard.unregister(owner: editingOwner) }
        }
        .onChange(of: inviting) { _, shown in
            if !shown { exitGuard.unregister(owner: invitingOwner) }
        }
        .onChange(of: group == nil, initial: true) { _, lostAccess in
            guard lostAccess else { return }
            exitGuard.unregister(owner: editingOwner)
            exitGuard.unregister(owner: invitingOwner)
        }
    }
}

struct GroupPolicyChoice: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button {
            if !selected { action() }
        } label: {
            HStack {
                Text(title)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct GroupPolicyView: View {
    enum Policy {
        case membership, speaking

        var title: LocalizedStringKey {
            switch self {
            case .membership: "Membership messages"
            case .speaking: "Speaking permissions"
            }
        }
    }

    let chatID: String
    @ObservedObject var store: ChatStore
    let policy: Policy
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        Form {
            if let group = store.groupInfoByChatID[chatID], group.myRole == .admin {
                switch policy {
                case .membership:
                    Section {
                        ForEach(MembershipMessageVisibility.allCases, id: \.self) { choice in
                            GroupPolicyChoice(
                                title: choice.localizedTitle,
                                selected: group.membershipMessagePolicy?.visibility == choice
                            ) {
                                save {
                                    _ = try await store.updateGroup(
                                        chatID: chatID,
                                        body: .init(membershipMessageVisibility: choice))
                                }
                            }
                        }
                    } header: {
                        Text("Who can see membership messages")
                    } footer: {
                        Text(
                            "Applies to past and new membership messages. Account preferences may hide them further."
                        )
                    }
                    .accessibilityIdentifier("group-membership-visibility-picker")
                case .speaking:
                    Section {
                        ForEach(SpeakingMode.allCases, id: \.self) { choice in
                            GroupPolicyChoice(
                                title: choice.localizedTitle, selected: group.speakingMode == choice
                            ) {
                                save {
                                    _ = try await store.updateGroupSpeakingMode(
                                        chatID: chatID, speakingMode: choice)
                                }
                            }
                        }
                    } footer: {
                        if let mode = group.speakingMode { Text(mode.groupRestrictionExplanation) }
                        Text(
                            "Group and personal restrictions use the stricter setting. Admins are exempt."
                        )
                    }
                    .accessibilityIdentifier("group-speaking-mode-picker")
                }
            }
            if saving { ProgressView() }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .disabled(saving)
        .navigationTitle(policy.title)
        .modifier(GroupInfoDestinationNavigation())
        .voicePlaybackHeader()
    }

    private func save(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !saving else { return }
        saving = true
        failure = nil
        let session = store.sessionRevision
        Task {
            defer { saving = false }
            guard store.sessionRevision == session,
                store.groupInfoByChatID[chatID]?.myRole == .admin
            else { return }
            do { try await operation() } catch is CancellationError {} catch {
                if store.sessionRevision == session { failure = error.localizedDescription }
            }
        }
    }
}
