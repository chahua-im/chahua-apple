import ChahuaAPI
import Combine
import Foundation

struct GroupMemberChange {
    let chatID: String
    let uid: Int32
    let member: MemberResponse?
}

extension MemberResponse {
    func applying(_ change: MemberSpeakingModeResponse) -> Self {
        .init(
            uid: uid, username: username, avatarUrl: avatarUrl,
            role: change.role, speakingMode: change.speakingMode)
    }

    func applying(_ change: MemberResponse) -> Self {
        .init(
            uid: uid, username: username, avatarUrl: avatarUrl,
            role: change.role, speakingMode: change.speakingMode)
    }
}

@MainActor
final class GroupMembersModel: ObservableObject {
    enum LoadPhase: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    @Published private(set) var members: [MemberResponse] = []
    @Published private(set) var canManageMembers = false
    @Published private(set) var nextCursor: Int32?
    @Published private(set) var loadPhase: LoadPhase = .idle
    @Published private(set) var isLoadingMore = false
    @Published private(set) var loadError: String?
    @Published private(set) var loadMoreError: String?

    private let chatID: String
    private let currentUserID: Int32
    private let store: ChatStore
    private var query = ""
    private var searchMode = "autocomplete"
    private var queryRevision = 0
    private var firstPageTask: Task<Void, Never>?
    private var nextPageTask: Task<Void, Never>?
    private var loadMoreRequested = false
    private let sessionRevision: Int
    private var observations = Set<AnyCancellable>()

    init(chatID: String, currentUserID: Int32, store: ChatStore) {
        self.chatID = chatID
        self.currentUserID = currentUserID
        self.store = store
        sessionRevision = store.sessionRevision
        store.$groupInfoByChatID
            .map { $0[chatID]?.myRole }
            .removeDuplicates()
            .sink { [weak self] role in
                guard let self, self.isCurrentSession else { return }
                self.canManageMembers = role == .admin
            }
            .store(in: &observations)
        store.groupMemberChanges
            .sink { [weak self] change in
                guard let self, self.isCurrentSession, change.chatID == chatID,
                    let index = self.members.firstIndex(where: { $0.uid == change.uid })
                else { return }
                if let member = change.member {
                    self.members[index] = self.members[index].applying(member)
                } else {
                    self.members.remove(at: index)
                }
            }
            .store(in: &observations)
        store.$state.map(\.realtimeStatus).removeDuplicates().dropFirst()
            .sink { [weak self] status in
                guard let self, status == .connected, self.loadPhase != .idle else { return }
                Task { await self.refresh() }
            }
            .store(in: &observations)
        store.chatAccessInvalidations
            .sink { [weak self] revoked in
                guard let self, revoked == chatID else { return }
                self.cancelPendingRequests()
                self.members = []
                self.canManageMembers = false
                self.nextCursor = nil
            }
            .store(in: &observations)
        store.$sessionRevision
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.cancelPendingRequests()
                self.members = []
                self.canManageMembers = false
                self.nextCursor = nil
            }
            .store(in: &observations)
    }

    deinit {
        firstPageTask?.cancel()
        nextPageTask?.cancel()
    }

    var isInitialLoad: Bool {
        loadPhase == .loading && members.isEmpty
    }

    private var isCurrentSession: Bool {
        store.sessionRevision == sessionRevision && store.currentUserProfile?.uid == currentUserID
    }

    func loadIfNeeded() async {
        guard isCurrentSession, loadPhase == .idle else { return }
        await startFirstPage(
            query: query, mode: searchMode, debounce: false
        ).value
    }

    func refresh() async {
        guard isCurrentSession else { return }
        await startFirstPage(
            query: query, mode: searchMode, debounce: false
        ).value
    }

    func updateSearchQuery(_ value: String) {
        let normalized = normalizedQuery(value)
        guard normalized != query || searchMode != "autocomplete" else { return }
        _ = startFirstPage(
            query: normalized, mode: "autocomplete", debounce: true)
    }

    func submitSearch(_ value: String) {
        let normalized = normalizedQuery(value)
        _ = startFirstPage(
            query: normalized, mode: "submitted", debounce: false)
    }

    func loadMore() {
        guard isCurrentSession, loadPhase == .loaded, nextCursor != nil else { return }
        if isLoadingMore || nextPageTask != nil {
            loadMoreRequested = true
            return
        }
        guard let after = nextCursor else { return }

        let revision = queryRevision
        let requestQuery = query
        let requestMode = searchMode
        isLoadingMore = true
        loadMoreError = nil
        let task = Task { [weak self] in
            guard let self else { return }
            var didLoadPage = false
            defer {
                if self.queryRevision == revision {
                    let shouldContinue = didLoadPage && self.loadMoreRequested
                    self.loadMoreRequested = false
                    self.isLoadingMore = false
                    self.nextPageTask = nil
                    if shouldContinue { self.loadMore() }
                }
            }

            do {
                let response = try await self.store.groupMembers(
                    chatID: self.chatID,
                    query: .init(
                        q: requestQuery.isEmpty ? nil : requestQuery,
                        mode: requestMode,
                        limit: 50,
                        after: after
                    )
                )
                try Task.checkCancellation()
                guard response.nextCursor != after else { throw APIError.unexpectedResponse }
                guard self.isCurrentSession, self.queryRevision == revision else { return }
                self.members = self.merging(self.members, with: response.members)
                self.nextCursor = response.nextCursor
                didLoadPage = true
            } catch is CancellationError {
                // A changed search term or a disappeared screen owns cancellation.
            } catch {
                guard self.isCurrentSession, self.queryRevision == revision else { return }
                self.loadMoreRequested = false
                self.loadMoreError = error.localizedDescription
            }
        }
        nextPageTask = task
    }

    func cancelPendingRequests() {
        firstPageTask?.cancel()
        nextPageTask?.cancel()
        firstPageTask = nil
        nextPageTask = nil
        queryRevision &+= 1
        isLoadingMore = false
        loadMoreRequested = false
        if loadPhase == .loading { loadPhase = .idle }
    }

    private func startFirstPage(
        query nextQuery: String,
        mode nextMode: String,
        debounce: Bool
    ) -> Task<Void, Never> {
        guard isCurrentSession else { return Task {} }
        firstPageTask?.cancel()
        nextPageTask?.cancel()
        firstPageTask = nil
        nextPageTask = nil
        queryRevision &+= 1
        let revision = queryRevision
        query = nextQuery
        searchMode = nextMode
        nextCursor = nil
        isLoadingMore = false
        loadMoreRequested = false
        loadError = nil
        loadMoreError = nil
        loadPhase = .loading

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.queryRevision == revision { self.firstPageTask = nil }
            }

            do {
                if debounce {
                    try await Task.sleep(for: .milliseconds(200))
                }
                try Task.checkCancellation()
                let response = try await self.store.groupMembers(
                    chatID: self.chatID,
                    query: .init(
                        q: nextQuery.isEmpty ? nil : nextQuery,
                        mode: nextMode,
                        limit: 50
                    )
                )
                try Task.checkCancellation()
                guard self.isCurrentSession, self.queryRevision == revision else { return }
                self.members = self.deduplicated(response.members)
                self.nextCursor = response.nextCursor
                self.loadPhase = .loaded
            } catch is CancellationError {
                // The next request will own state after a new search or dismissal.
            } catch {
                guard self.isCurrentSession, self.queryRevision == revision else { return }
                self.loadError = error.localizedDescription
                self.loadPhase = self.members.isEmpty ? .failed : .loaded
            }
        }
        firstPageTask = task
        return task
    }

    private func normalizedQuery(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func deduplicated(_ candidates: [MemberResponse]) -> [MemberResponse] {
        merging([], with: candidates)
    }

    private func merging(_ existing: [MemberResponse], with incoming: [MemberResponse])
        -> [MemberResponse]
    {
        var knownIDs = Set<Int32>()
        var result: [MemberResponse] = []
        result.reserveCapacity(existing.count + incoming.count)
        for member in existing where knownIDs.insert(member.uid).inserted {
            result.append(member)
        }
        for member in incoming where knownIDs.insert(member.uid).inserted {
            result.append(member)
        }
        return result
    }
}

enum GroupMembersActionError: LocalizedError {
    case notAuthorized

    var errorDescription: String? {
        AppLanguage.localized("You no longer have permission to manage group members.")
    }
}
