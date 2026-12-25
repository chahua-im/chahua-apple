import ChahuaAPI
import Foundation
import SwiftUI

struct GroupMembersView: View {
    @StateObject private var model: GroupMembersModel
    @State private var searchText = ""
    let chatID: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openUserProfile) private var openUserProfile

    init(chatID: String, currentUserID: Int32, store: ChatStore) {
        self.chatID = chatID
        _model = StateObject(
            wrappedValue: GroupMembersModel(
                chatID: chatID, currentUserID: currentUserID, store: store)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search members", text: $searchText)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .submitLabel(.search)
                        #endif
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ChahuaTheme.secondaryBackground, in: RoundedRectangle(cornerRadius: 10))

                #if os(macOS)
                    // Refresh belongs to the inspector, not the main window toolbar.
                    CircularHeaderButton(systemImage: "arrow.clockwise") {
                        Task { await model.refresh() }
                    }
                    .accessibilityLabel("Refresh")
                    .disabled(model.loadPhase == .loading)
                #endif
            }

            LazyVStack(spacing: 0) {
                if model.isInitialLoad {
                    ProgressView("Loading group members…")
                        .padding(20)
                } else if model.loadPhase == .failed {
                    ChahuaRecoverableErrorView(
                        title: "Couldn’t load group members",
                        message: "Check your connection and try again.",
                        retryTitle: "Retry",
                        onRetry: { Task { await model.refresh() } }
                    )
                    .padding(16)
                } else {
                    membersContent
                }
            }
            .frame(maxWidth: .infinity)
            .background(
                ChahuaTheme.ChatBubble.incomingBackground(for: colorScheme),
                in: RoundedRectangle(cornerRadius: 18)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18))
        }
        #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await model.refresh() }
                    }
                    .disabled(model.loadPhase == .loading)
                }
            }
        #endif
        .onSubmit { model.submitSearch(searchText) }
        .onChange(of: searchText) { _, value in model.updateSearchQuery(value) }
        .task { await model.loadIfNeeded() }
        .onDisappear { model.cancelPendingRequests() }
    }

    @ViewBuilder
    private var membersContent: some View {
        if model.loadPhase == .loading {
            HStack(spacing: ChahuaTheme.Spacing.small) {
                ProgressView()
                Text("Refreshing group members…")
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Refreshing group members…")
        }

        if model.loadError != nil {
            ChahuaRecoverableErrorView(
                title: "Couldn’t refresh group members",
                message: "The current directory is still shown. Try again to refresh it.",
                retryTitle: "Retry",
                onRetry: { Task { await model.refresh() } }
            )
            .padding(16)
        }

        if model.members.isEmpty, model.loadPhase == .loaded {
            ChahuaEmptyStateView(
                title: searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "No group members"
                    : "No matching members",
                message: searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Members will appear here when they are available."
                    : "Try a different name or submit a more specific search.",
                systemImage: "person.2"
            )
            .padding(20)
        }

        ForEach(model.members) { member in
            VStack(spacing: 0) {
                memberRow(member)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                if member.uid != model.members.last?.uid {
                    Divider()
                        .padding(.leading, 68)
                }
            }
            .onAppear {
                if member.uid == model.members.last?.uid {
                    model.loadMore()
                }
            }
        }

        if model.isLoadingMore {
            HStack {
                Spacer()
                ProgressView("Loading more members…")
                    .controlSize(.small)
                Spacer()
            }
            .accessibilityLabel("Loading more group members")
            .padding(16)
        } else if model.loadMoreError != nil {
            HStack {
                VStack(alignment: .leading, spacing: ChahuaTheme.Spacing.xSmall) {
                    Text("Couldn’t load more members")
                    Text("Try again to continue the directory.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Retry") { model.loadMore() }
                    .buttonStyle(.bordered)
            }
            .padding(16)
        } else if model.nextCursor != nil {
            Button("Load more members") { model.loadMore() }
                .padding(16)
        }
    }

    private func memberRow(_ member: MemberResponse) -> some View {
        Button {
            openUserProfile(.init(uid: member.uid, groupID: chatID))
        } label: {
            memberRowLabel(member)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("group-member-\(member.uid)")
        .accessibilityLabel(memberName(member))
        .accessibilityValue(Text(memberRoleLabel(member.role)))
    }

    private func memberRowLabel(_ member: MemberResponse) -> some View {
        HStack(spacing: ChahuaTheme.Spacing.medium) {
            AvatarView(
                url: member.avatarUrl.flatMap(URL.init(string:)),
                displayName: memberName(member),
                diameter: 40
            )
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(memberName(member))
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if model.canManageMembers, member.role == .member,
                    let mode = member.speakingMode, mode != .unrestricted
                {
                    Text(mode.localizedTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if member.role == .admin {
                Text("Admin")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ChahuaTheme.secondaryBackground, in: Capsule())
            }

            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }

    private func memberName(_ member: MemberResponse) -> String {
        let username = member.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        return username?.isEmpty == false ? username! : AppLanguage.localized("User \(member.uid)")
    }

    private func memberRoleLabel(_ role: GroupRole) -> LocalizedStringKey {
        role == .admin ? "Admin" : "Member"
    }
}
