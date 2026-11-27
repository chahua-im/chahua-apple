import ChahuaAPI
import Combine
import Foundation

/// Lists are complete, caller-owned snapshots. Writes use the existing friend overrides;
/// inherit removes an exception rather than copying today's global default.
@MainActor
final class PrivacyExceptionsModel: ObservableObject {
    enum Mutation {
        case override(MemberSummary, Bool?)
        case clear
    }

    @Published private(set) var rows: [PrivacyException]?
    @Published private(set) var friends: [MemberSummary]?
    @Published private(set) var isLoading = false
    @Published private(set) var friendsLoading = false
    @Published private(set) var loadFailed = false
    @Published private(set) var friendsFailed = false
    @Published private(set) var saveFailed = false
    @Published private(set) var isSaving = false

    let kind: PrivacyExceptionKind
    private let store: ChatStore
    private var revision = 0
    private var listRevision = 0
    private var pending: Mutation?
    private var mutationTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var observations = Set<AnyCancellable>()

    init(store: ChatStore, kind: PrivacyExceptionKind) {
        self.store = store
        self.kind = kind
        store.$currentUserProfile.map { $0?.uid }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.reset() }.store(in: &observations)
        store.$sessionRevision.dropFirst()
            .sink { [weak self] _ in self?.reset() }.store(in: &observations)
        store.privacyOverridesChanged.sink { [weak self] changed in
            guard let self, changed == kind, !isSaving else { return }
            refreshTask?.cancel()
            refreshTask = Task { [weak self] in await self?.load() }
        }.store(in: &observations)
    }

    func load() async {
        guard !isSaving, store.currentUserProfile != nil else { return }
        listRevision &+= 1
        let request = listRevision
        let account = revision
        isLoading = true
        loadFailed = false
        defer { if revision == account && listRevision == request { isLoading = false } }
        do {
            let response = try await store.privacyExceptions(kind: kind)
            try Task.checkCancellation()
            guard revision == account, listRevision == request else { return }
            // UID identity also prevents duplicate rows from enabling duplicate adds.
            rows = Dictionary(
                response.exceptions.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new }
            )
            .values.sorted { $0.id < $1.id }
        } catch {
            guard revision == account, listRevision == request else { return }
            if !(error is CancellationError) && !Task.isCancelled { loadFailed = true }
        }
    }

    func loadFriends() async {
        guard !friendsLoading, store.currentUserProfile != nil else { return }
        let account = revision
        friendsLoading = true
        friendsFailed = false
        defer { if revision == account { friendsLoading = false } }
        do {
            let response = try await store.privacyFriends()
            try Task.checkCancellation()
            guard revision == account else { return }
            friends = Dictionary(
                response.friends.map { ($0.user.uid, $0.user) }, uniquingKeysWith: { _, new in new }
            )
            .values.sorted { $0.uid < $1.uid }
        } catch {
            guard revision == account else { return }
            if !(error is CancellationError) && !Task.isCancelled { friendsFailed = true }
        }
    }

    func save(user: MemberSummary, share: Bool?) {
        let existing = rows?.first { $0.id == user.uid }
        if existing?.share == share { return }
        begin(.override(user, share))
    }

    func clear() { begin(.clear) }

    func retrySave() {
        guard let pending else { return }
        begin(pending)
    }

    private func begin(_ mutation: Mutation) {
        guard !isSaving, rows != nil, store.currentUserProfile != nil else { return }
        isSaving = true
        saveFailed = false
        pending = mutation
        listRevision &+= 1
        isLoading = false
        let account = revision
        mutationTask = Task { [weak self] in
            guard let self, revision == account, !Task.isCancelled else { return }
            defer { if revision == account { isSaving = false } }
            do {
                switch mutation {
                case .clear:
                    try await store.clearPrivacyExceptions(kind: kind)
                    guard revision == account else { return }
                    rows = []
                case .override(let user, let share):
                    let saved: Bool?
                    switch kind {
                    case .presence:
                        let result = try await store.updateFriendPresenceSettings(
                            peerUID: user.uid,
                            override: share.map { $0 ? .share : .hide } ?? .inherit)
                        saved = result.override == .inherit ? nil : result.override == .share
                    case .readReceipts:
                        let result = try await store.updateFriendReadReceiptSettings(
                            peerUID: user.uid,
                            override: share.map { $0 ? .share : .hide } ?? .inherit)
                        saved = result.override == .inherit ? nil : result.override == .share
                    }
                    guard revision == account else { return }
                    var next = rows?.filter { $0.id != user.uid } ?? []
                    if let saved { next.append(PrivacyException(user: user, share: saved)) }
                    rows = next.sorted { $0.id < $1.id }
                }
                guard revision == account else { return }
                pending = nil
            } catch {
                guard revision == account else { return }
                if !(error is CancellationError) && !Task.isCancelled { saveFailed = true }
            }
        }
    }

    func stop() {
        refreshTask?.cancel()
        // Let a committed write update account state even when navigation changes.
        // No automatic mutation retries: ambiguous failures remain explicit retries.
    }

    private func reset() {
        revision &+= 1
        listRevision &+= 1
        mutationTask?.cancel()
        refreshTask?.cancel()
        rows = nil
        friends = nil
        pending = nil
        isLoading = false
        friendsLoading = false
        isSaving = false
        loadFailed = false
        friendsFailed = false
        saveFailed = false
    }
}
