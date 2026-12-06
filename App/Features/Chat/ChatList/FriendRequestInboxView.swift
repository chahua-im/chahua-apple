import ChahuaAPI
import SwiftUI

/// Observe inbox changes here instead of republishing them through ChatStore.
struct FriendRequestInboxView: View {
    enum Content { case status, requests }

    @ObservedObject var inbox: FriendRequestInbox
    let currentUserID: Int32
    let canFetchHistory: Bool
    let content: Content
    var onOpenRequest: ((FriendRequestProfileContext) -> Void)?
    @Environment(\.isWideChatLayout) private var isWideChatLayout

    private var usesDesktopDensity: Bool {
        ConversationListMetrics.usesDesktopDensity(isWide: isWideChatLayout)
    }

    var body: some View {
        Group {
            switch content {
            case .status:
                status
            case .requests:
                ForEach(inbox.requests) { request in
                    FriendRequestInboxRow(
                        request: request, currentUserID: currentUserID,
                        canDecide: canFetchHistory && !inbox.busyIDs.contains(request.id),
                        onOpenRequest: onOpenRequest,
                        onDecide: { decision in
                            Task { await inbox.decide(request, decision) }
                        })
                }
            }
        }
        #if os(macOS)
            .padding(.horizontal, usesDesktopDensity ? 8 : 0)
            .padding(.bottom, usesDesktopDensity ? 2 : 0)
        #else
            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
        #endif
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private var status: some View {
        if inbox.isLoading && inbox.requests.isEmpty {
            ProgressView("Loading requests…")
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        if let error = inbox.error {
            HStack(spacing: 8) {
                Text(error)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button("Retry") {
                    Task { await inbox.refresh() }
                }
                .disabled(!canFetchHistory || inbox.isLoading)
            }
            .font(.caption)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

private struct FriendRequestInboxRow: View {
    let request: FriendRequest
    let currentUserID: Int32
    let canDecide: Bool
    let onOpenRequest: ((FriendRequestProfileContext) -> Void)?
    let onDecide: (FriendRequestDecision) -> Void
    @Environment(\.isWideChatLayout) private var isWideChatLayout

    private var displayName: String {
        if let username = request.from.username, !username.isEmpty { return username }
        return String(format: AppLanguage.localized("User %d"), request.from.uid)
    }

    private var subtitle: String {
        if let question = request.question, !question.isEmpty {
            return String(
                format: AppLanguage.localized("Q: %@ · A: %@"),
                question, request.message ?? "")
        }
        if let message = request.message, !message.isEmpty { return message }
        return AppLanguage.localized("Friend request")
    }

    private var usesDesktopDensity: Bool {
        ConversationListMetrics.usesDesktopDensity(isWide: isWideChatLayout)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                onOpenRequest?(
                    FriendRequestProfileContext(request: request, currentUserID: currentUserID))
            } label: {
                ConversationListRowContent(isWide: isWideChatLayout) { diameter in
                    AvatarView(
                        url: request.from.avatarUrl.flatMap(URL.init(string:)),
                        displayName: displayName, diameter: diameter
                    )
                    .accessibilityHidden(true)
                } title: {
                    Text(verbatim: displayName)
                } titleAccessory: {
                    EmptyView()
                } subtitle: {
                    Text(verbatim: subtitle)
                } subtitleAccessories: {
                    EmptyView()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onOpenRequest == nil)
            .accessibilityIdentifier("friend-request-profile-\(request.id)")

            HStack(spacing: 0) {
                decisionButton("Accept", symbol: "checkmark", decision: .accept)
                decisionButton("Reject", symbol: "xmark", decision: .reject)
                decisionButton("Archive", symbol: "archivebox", decision: .archive)
            }
            .disabled(!canDecide)
            .padding(.trailing, usesDesktopDensity ? 10 : 8)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friend-request-\(request.id)")
    }

    private func decisionButton(
        _ label: LocalizedStringKey, symbol: String, decision: FriendRequestDecision
    ) -> some View {
        Button {
            onDecide(decision)
        } label: {
            Image(systemName: symbol)
                .font(usesDesktopDensity ? .system(size: 13) : .body)
                .frame(
                    width: usesDesktopDensity ? 28 : 44,
                    height: usesDesktopDensity ? 28 : 44
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(decision == .reject ? Color.red : ChahuaTheme.ChatList.primary)
        .accessibilityLabel(Text(label))
        .help(Text(label))
        .accessibilityIdentifier("friend-request-\(decision.rawValue)-\(request.id)")
    }
}
