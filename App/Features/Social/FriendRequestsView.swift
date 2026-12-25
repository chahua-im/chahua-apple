import ChahuaAPI
import SwiftUI

extension FriendRequest {
    func isIncoming(for account: Int32) -> Bool {
        direction.map { $0 == .incoming } ?? (to.uid == account)
    }

    func visibleStatus(for account: Int32) -> FriendRequestStatus {
        status == .archived && !isIncoming(for: account) ? .pending : status
    }

    private var unresolved: Bool { status == .pending || status == .archived }

    static func history(_ records: [Self], for account: Int32) -> [Self] {
        var history = records.filter { $0.status != .pending || !$0.isIncoming(for: account) }
        history.sort { a, b in
            if a.unresolved != b.unresolved { return a.unresolved }
            return a.createdAt > b.createdAt
        }
        return history
    }
}

struct FriendRequestProfileContext: Hashable, Identifiable {
    let id: String
    let peerUID: Int32
    let incoming: Bool
    let status: FriendRequestStatus
    let question: String?
    let message: String?

    var needsDecision: Bool {
        incoming && (status == .pending || status == .archived)
    }

    // A historical snapshot is display data, never authority to act on a newer request.
    func stillActionable(in requests: [FriendRequest], for account: Int32) -> Bool {
        needsDecision
            && requests.contains {
                $0.id == id && $0.from.uid == peerUID && $0.to.uid == account
                    && $0.isIncoming(for: account)
                    && ($0.status == .pending || $0.status == .archived)
            }
    }

    init(request: FriendRequest, currentUserID: Int32) {
        incoming = request.isIncoming(for: currentUserID)
        status = request.status
        id = request.id
        peerUID = incoming ? request.from.uid : request.to.uid
        question = request.question
        message = request.message
    }
}

struct FriendRequestsView: View {
    let currentUserID: Int32
    @ObservedObject var store: ChatStore
    let onOpenRequest: (FriendRequestProfileContext) -> Void
    @State private var requests: [FriendRequest] = []
    @State private var loading = false
    @State private var busyID: String?
    @State private var error: String?
    @State private var revision = 0
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            if loading { ProgressView("Loading requests…") }
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Refresh") { Task { await load() } }.disabled(busyID != nil)
            }
            ForEach(requests) { request in
                requestRow(request)
            }
            if !loading && error == nil && requests.isEmpty {
                Text("No friend requests")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Friend Requests")
        .listStyle(.plain)
        .task { await load() }
        .refreshable { await load() }
        .onReceive(store.socialInvalidations) { _ in
            // Fence any older snapshot immediately, before the refresh task starts.
            revision &+= 1
            loading = true
            guard busyID == nil else { return }
            Task { await load() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await load() } }
        }
    }

    private func requestRow(_ request: FriendRequest) -> some View {
        let incoming = request.isIncoming(for: currentUserID)
        let peer = incoming ? request.from : request.to
        let displayName = peer.username ?? String(peer.uid)
        let actionable = incoming && request.status == .archived
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    onOpenRequest(
                        FriendRequestProfileContext(request: request, currentUserID: currentUserID))
                } label: {
                    HStack(spacing: 12) {
                        AvatarView(
                            url: peer.avatarUrl.flatMap(URL.init(string:)),
                            displayName: displayName, diameter: 48)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(displayName)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(
                                incoming
                                    ? LocalizedStringKey("Friend request") : "Friend request sent"
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Text(statusTitle(request.visibleStatus(for: currentUserID)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let question = request.question {
                Text(question)
                    .font(.subheadline.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let message = request.message {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if actionable {
                HStack {
                    Button("Accept") { Task { await decide(request, .accept) } }
                    Button("Reject", role: .destructive) { Task { await decide(request, .reject) } }
                    if busyID == request.id { ProgressView().controlSize(.small) }
                }
                .buttonStyle(.bordered)
                .disabled(busyID != nil || loading)
            }
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
    }

    private func statusTitle(_ status: FriendRequestStatus) -> String {
        switch status {
        case .pending: AppLanguage.localized("Pending")
        case .archived: AppLanguage.localized("Archived")
        case .accepted: AppLanguage.localized("Accepted")
        case .rejected: AppLanguage.localized("Rejected")
        }
    }

    private func load() async {
        guard busyID == nil, store.currentUserProfile?.uid == currentUserID else { return }
        revision &+= 1
        let requestRevision = revision
        loading = true
        error = nil
        defer { if revision == requestRevision { loading = false } }
        do {
            let records = try await store.listFriendRequests(archived: true)
            try Task.checkCancellation()
            guard revision == requestRevision,
                store.currentUserProfile?.uid == currentUserID
            else { return }
            // Match the PWA history: sent, resolved, and archived incoming requests.
            // The pending inbox belongs to the Messages and Friends lists.
            requests = FriendRequest.history(records.requests, for: currentUserID)
        } catch is CancellationError {} catch {
            guard revision == requestRevision, store.currentUserProfile?.uid == currentUserID else {
                return
            }
            self.error = error.localizedDescription
        }
    }

    private func decide(_ request: FriendRequest, _ decision: FriendRequestDecision) async {
        guard busyID == nil, store.currentUserProfile?.uid == currentUserID else { return }
        busyID = request.id
        error = nil
        do {
            try await store.decideFriendRequest(id: request.id, decision: decision)
            guard store.currentUserProfile?.uid == currentUserID else {
                busyID = nil
                return
            }
            // Remove the successfully decided row before reloading. A failed read offers Refresh,
            // not a misleading repeat of the already committed accept/reject/archive action.
            requests.removeAll { $0.id == request.id }
            busyID = nil
            await load()
        } catch is CancellationError {
            busyID = nil
            await load()
        } catch {
            busyID = nil
            self.error = error.localizedDescription
            // A concurrent decision may have resolved this request on another device.
            // Refresh authoritative rows while retaining the action failure for the user.
            let actionError = error.localizedDescription
            await load()
            self.error = actionError
        }
    }
}
