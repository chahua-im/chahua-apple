import ChahuaAPI
import Combine
import SwiftUI

struct GroupInviteInboxEntry: View {
    @ObservedObject var inbox: JoinRequestInbox
    let open: () -> Void

    var body: some View {
        let total = inbox.chats.reduce(0) { $0 + $1.count }
        if total > 0 {
            Button(action: open) {
                HStack {
                    Label("Join Requests", systemImage: "person.2.badge.plus")
                    Spacer()
                    ConversationListActivityBadge(isSingleCharacter: total < 10) {
                        Text(total, format: .number)
                    }
                }
                .modifier(ConversationListRowLayout())
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        } else if inbox.failed {
            HStack {
                Text("Could not load join requests.").foregroundStyle(.secondary)
                Spacer()
                Button("Retry") { inbox.refresh() }
            }.padding(10)
        }
    }
}

struct GroupInviteInboxView: View {
    let store: ChatStore
    @ObservedObject var inbox: JoinRequestInbox
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if inbox.failed {
                    Text("Could not load join requests.")
                    Button("Retry") { inbox.refresh() }
                } else if inbox.chats.isEmpty {
                    Text("No pending join requests").foregroundStyle(.secondary)
                }
                ForEach(inbox.chats) { chat in
                    NavigationLink(value: chat.id) {
                        Text(chat.chatName.isEmpty ? AppLanguage.localized("Group") : chat.chatName)
                            .badge(chat.count)
                    }
                }
            }
            .navigationTitle("Join Requests")
            .navigationDestination(for: String.self) { id in
                GroupInviteReviewView(store: store, chatID: id).voicePlaybackHeader()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .voicePlaybackHeader()
        }
        .voicePlaybackCover { dismiss() }
        .frame(minWidth: 300, idealWidth: 440, minHeight: 360, idealHeight: 540)
        .task { if inbox.failed { inbox.refresh() } }
    }
}

struct GroupInviteReviewLink: View {
    let store: ChatStore
    let chatID: String
    @ObservedObject private var inbox: JoinRequestInbox

    init(store: ChatStore, chatID: String) {
        self.store = store
        self.chatID = chatID
        inbox = store.joinRequestInbox
    }

    var body: some View {
        NavigationLink {
            GroupInviteReviewView(store: store, chatID: chatID)
                .modifier(GroupInfoDestinationNavigation())
                .voicePlaybackHeader()
        } label: {
            HStack {
                Label("Join Requests", systemImage: "person.2.badge.plus")
                let count = inbox.count(for: chatID)
                if count > 0 {
                    Spacer()
                    ConversationListActivityBadge(isSingleCharacter: count < 10) {
                        Text(count, format: .number)
                    }
                }
            }
        }
    }
}

private struct GroupInviteReviewView: View {
    @ObservedObject var store: ChatStore
    @StateObject private var model: GroupInviteReviewModel
    @State private var profile: UserProfileRoute?
    @State private var profileChat: ChatListItem?
    @Environment(\.scenePhase) private var phase

    init(store: ChatStore, chatID: String) {
        self.store = store
        _model = StateObject(wrappedValue: GroupInviteReviewModel(store: store, chatID: chatID))
    }

    var body: some View {
        Group {
            if let uid = store.currentUserProfile?.uid, model.isCurrent {
                requests
                    .modifier(
                        UserProfilePresentation(route: $profile, currentUserID: uid, store: store) {
                            chat in
                            profile = nil
                            profileChat = chat
                        }
                    )
                    .navigationDestination(item: $profileChat) { chat in
                        ChatDetailPresentation(chat: chat, currentUserID: uid, store: store)
                    }
            } else {
                Text("Only group administrators can review join requests.").foregroundStyle(
                    .secondary)
            }
        }
        .navigationTitle("Join Requests")
        .onReceive(store.joinRequestInbox.accessLost) {
            if $0 == model.chatID { model.invalidate() }
        }
        .onReceive(store.chatAccessInvalidations) { if $0 == model.chatID { model.invalidate() } }
        .onChange(of: store.state.realtimeStatus) { _, status in
            if status == .connected { Task { await model.load() } }
        }
        .onChange(of: phase) { _, phase in
            if phase == .active, model.failed { Task { await model.load() } }
        }
        .task { await model.load() }
        .task {
            let id = model.chatID
            let events = store.joinRequestInbox.changed.filter { $0 == id }
                .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)
            for await _ in events.values { Task { await model.load() } }
        }
    }

    private var requests: some View {
        List {
            if let name = model.groupName { Text(name).font(.headline) }
            if let notice = model.notice { Text(notice).foregroundStyle(.secondary) }
            if model.failed {
                Text("Could not load join requests.")
                Button("Retry") { Task { await model.load(more: model.failedMore) } }
            } else if !model.loading && model.rows.isEmpty {
                Text("No pending join requests").foregroundStyle(.secondary)
            }
            ForEach(model.rows) { request in
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        profile = UserProfileRoute(uid: request.applicantUid)
                    } label: {
                        HStack {
                            let name =
                                request.applicantName
                                ?? String(
                                    format: AppLanguage.localized("User %d"), request.applicantUid)
                            AvatarView(
                                url: request.applicantAvatarUrl.flatMap(URL.init(string:)),
                                displayName: name, diameter: 36)
                            VStack(alignment: .leading) {
                                Text(name).font(.headline)
                                Text(
                                    request.createdAt,
                                    format: .dateTime.year().month().day().hour().minute()
                                )
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.buttonStyle(.plain)
                    if let question = request.verificationQuestion {
                        Text("Question").font(.caption).foregroundStyle(.secondary)
                        Text(question).textSelection(.enabled)
                    }
                    if let message = request.verificationMessage {
                        Text(
                            request.verificationQuestion == nil ? "Verification message" : "Answer"
                        )
                        .font(.caption).foregroundStyle(.secondary)
                        Text(message).textSelection(.enabled)
                    }
                    HStack {
                        Button("Approve") { Task { await model.decide(request.id, .approve) } }
                        Button("Reject", role: .destructive) {
                            Task { await model.decide(request.id, .reject) }
                        }
                        if model.busy.contains(request.id) { ProgressView().controlSize(.small) }
                    }.buttonStyle(.bordered).disabled(model.busy.contains(request.id))
                }.padding(.vertical, 6)
            }
            if model.loading {
                ProgressView()
            } else if model.cursor != nil && !model.failed {
                Button("Load More") { Task { await model.load(more: true) } }
            }
        }
        .refreshable { await model.load() }
    }
}

@MainActor
final class GroupInviteReviewModel: ObservableObject {
    let chatID: String
    let groupName: String?
    private let store: ChatStore
    private let account: Int32?
    private let revision: Int
    @Published private(set) var rows: [InviteJoinRequest] = []
    @Published private(set) var cursor: String?
    @Published private(set) var busy = Set<String>()
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    @Published private(set) var notice: String?
    @Published private var revoked = false
    private(set) var failedMore = false
    private var refreshQueued = false
    private var removedDuringLoad = Set<String>()

    init(store: ChatStore, chatID: String) {
        self.store = store
        self.chatID = chatID
        groupName =
            store.groupInfoByChatID[chatID]?.name
            ?? store.joinRequestInbox.chats.first { $0.id == chatID }?.chatName
        account = store.currentUserProfile?.uid
        revision = store.sessionRevision
    }

    var isCurrent: Bool {
        !revoked && account != nil && store.currentUserProfile?.uid == account
            && store.sessionRevision == revision
    }

    func invalidate() {
        revoked = true
        rows = []
        cursor = nil
        busy.removeAll()
    }

    func load(more: Bool = false) async {
        guard isCurrent, !Task.isCancelled, !more || cursor != nil else { return }
        if loading {
            if !more { refreshQueued = true }
            return
        }
        loading = true
        failed = false
        removedDuringLoad.removeAll()
        let after = more ? cursor : nil
        defer {
            loading = false
            if refreshQueued && isCurrent {
                refreshQueued = false
                Task { await load() }
            }
        }
        do {
            let page = try await store.listInviteJoinRequests(chatID: chatID, after: after)
            guard isCurrent else { return }
            guard after == nil || page.nextCursor != after else {
                throw APIError.unexpectedResponse
            }
            var seen = removedDuringLoad
            if more { seen.formUnion(rows.lazy.map(\.id)) }
            let pending = page.requests.filter {
                $0.chatId == chatID && $0.status == .pending && seen.insert($0.id).inserted
            }
            if more { rows.append(contentsOf: pending) } else { rows = pending }
            cursor = page.nextCursor
        } catch is CancellationError {} catch {
            guard isCurrent, !Task.isCancelled else { return }
            if Self.status(error) == 403 {
                invalidate()
                return
            }
            failedMore = more
            failed = true
        }
    }

    func decide(_ id: String, _ decision: InviteJoinRequestDecision) async {
        guard isCurrent, rows.contains(where: { $0.id == id }), busy.insert(id).inserted else {
            return
        }
        defer { busy.remove(id) }
        notice = nil
        do {
            _ = try await store.decideInviteJoinRequest(id: id, decision: decision)
            guard isCurrent else { return }
            remove(id)
        } catch is CancellationError {} catch {
            guard isCurrent else { return }
            switch Self.status(error) {
            case 404, 409, 410:
                remove(id)
                notice = AppLanguage.localized("This request is no longer pending.")
                store.joinRequestInbox.refresh()
                await load()
            case 403:
                // May mean the applicant lost eligibility, not that the reviewer was demoted.
                notice = AppLanguage.localized(
                    "Check your permissions and the applicant’s eligibility.")
                await load()
            default:
                notice = AppLanguage.localized("Could not review this request. Please try again.")
            }
        }
    }

    private func remove(_ id: String) {
        if loading { removedDuringLoad.insert(id) }
        rows.removeAll { $0.id == id }
    }

    private static func status(_ error: Error) -> Int? {
        switch error {
        case APIError.http(let status, _), APIError.invalidResponse(let status): status
        default: nil
        }
    }
}
