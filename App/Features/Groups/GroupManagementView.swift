import ChahuaAPI
import SwiftUI

struct GroupManagementView: View {
    let chat: ChatListItem
    let currentUserID: Int32
    private var chatID: String { chat.id }
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppLanguage.storageKey) private var languageRawValue = AppLanguage.system.rawValue
    @State private var updated = false
    @ObservedObject var store: ChatStore
    @ObservedObject var exitGuard: FormExitGuard
    @State private var editing = false
    @State private var editingOwner = UUID()
    @State private var inviting = false
    @State private var invitingOwner = UUID()

    private var cardBackground: Color {
        colorScheme == .light ? .white : ChahuaTheme.ChatBubble.incomingBackground(for: colorScheme)
    }

    private var group: GroupInfoResponse? {
        guard let info = store.groupInfoByChatID[chatID], info.kind == .group, info.myRole == .admin
        else { return nil }
        return info
    }

    var body: some View {
        ScrollView {
            if let group {
                VStack(spacing: 16) {
                    AvatarView(
                        url: group.avatar.flatMap(URL.init(string:)),
                        displayName: group.name ?? chat.chatDisplayName, diameter: 72)
                    VStack(spacing: 4) {
                        Text(group.name ?? chat.chatDisplayName)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        ChatPresenceContent(presence: store.presence) { snapshot in
                            if let subtitle = ChatPresenceDisplay.subtitle(
                                for: chat, in: snapshot,
                                language: AppLanguage(rawValue: languageRawValue) ?? .system)
                            {
                                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if updated {
                        Label("Group updated", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .task {
                                try? await Task.sleep(for: .seconds(3))
                                if !Task.isCancelled { updated = false }
                            }
                    }
                    VStack(spacing: 0) {
                        Button {
                            updated = false
                            editingOwner = UUID()
                            editing = true
                        } label: {
                            GroupInfoLinkLabel(title: "Edit group", symbol: "pencil")
                        }
                        .accessibilityIdentifier("group-edit-button")
                        Divider()
                        GroupMembersLink(chat: chat, currentUserID: currentUserID, store: store)
                        Divider()
                        Button {
                            invitingOwner = UUID()
                            inviting = true
                        } label: {
                            GroupInfoLinkLabel(title: "Invitations", symbol: "link")
                        }
                    }
                    .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Permissions").font(.subheadline).foregroundStyle(.secondary)
                            .padding(.leading, 12)
                        VStack(spacing: 0) {
                            if let mode = group.speakingMode {
                                NavigationLink {
                                    GroupPolicyView(chatID: chatID, store: store, policy: .speaking)
                                } label: {
                                    GroupInfoLinkLabel(
                                        title: "Speaking permissions", symbol: "bubble.left",
                                        value: mode.localizedTitle)
                                }
                            } else {
                                Text("Speaking permissions are unavailable.").foregroundStyle(
                                    .secondary
                                ).padding(12)
                            }
                            Divider()
                            if let visibility = group.membershipMessagePolicy?.visibility {
                                NavigationLink {
                                    GroupPolicyView(
                                        chatID: chatID, store: store, policy: .membership)
                                } label: {
                                    GroupInfoLinkLabel(
                                        title: "Membership messages", symbol: "bell",
                                        value: visibility.localizedTitle)
                                }
                            } else {
                                Text("Membership message policy is unavailable.").foregroundStyle(
                                    .secondary
                                ).padding(12)
                            }
                        }
                        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 560)
                .padding(12)
                .frame(maxWidth: .infinity)
            }
        }
        .background(ChahuaTheme.conversationBackground(for: colorScheme))
        .presenceScope(ChatPresenceDisplay.scope(for: chat), store: store)
        .navigationDestination(isPresented: $editing) {
            if let group {
                GroupEditingView(
                    store: store, exitGuard: exitGuard, exitOwner: editingOwner,
                    info: group, onBack: { editing = false }, onSaved: { updated = true }
                )
                .voicePlaybackHeader()
            }
        }
        .navigationDestination(isPresented: $inviting) {
            if group != nil {
                GroupInvitesView(
                    store: store, exitGuard: exitGuard, exitOwner: invitingOwner,
                    chatID: chatID, onBack: { inviting = false }
                )
                .modifier(GroupPanelNavigation(title: "Invitations"))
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
            .frame(minHeight: 34)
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
                        if let name = group.name {
                            Text(name)
                        } else {
                            Text("Who can see membership messages")
                        }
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
                    } header: {
                        if let name = group.name { Text(name) }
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
        .modifier(GroupPanelNavigation(title: policy.title))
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
                if store.sessionRevision == session {
                    failure = AppLanguage.localized("Couldn’t save group changes. Try again.")
                }
            }
        }
    }
}
