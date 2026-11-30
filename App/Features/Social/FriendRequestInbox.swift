import ChahuaAPI
import Combine
import Foundation

@MainActor
final class FriendRequestInbox: ObservableObject {
    @Published private(set) var requests: [FriendRequest] = []
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published private(set) var busyIDs: Set<String> = []

    private let listRequests: @MainActor () async throws -> FriendRequestsResponse
    private let decideRequest: @MainActor (String, FriendRequestDecision) async throws -> Void
    private var accountUID: Int32?
    private var accountGeneration: UInt64 = 0
    private var revision: UInt64 = 0
    private var activated = false
    private var hasLoaded = false
    private var dirty = true
    private var loadingTask: Task<Void, Never>?
    private var actionError: String?

    init(
        listRequests: @escaping @MainActor () async throws -> FriendRequestsResponse,
        decideRequest: @escaping @MainActor (String, FriendRequestDecision) async throws -> Void
    ) {
        self.listRequests = listRequests
        self.decideRequest = decideRequest
    }

    func setAccount(_ uid: Int32?) {
        guard accountUID != uid else { return }
        reset()
        accountUID = uid
    }

    func reset() {
        accountGeneration &+= 1
        loadingTask?.cancel()
        loadingTask = nil
        accountUID = nil
        revision = 0
        activated = false
        hasLoaded = false
        dirty = true
        actionError = nil
        requests = []
        isLoading = false
        error = nil
        busyIDs = []
    }

    func load() async {
        guard accountUID != nil else { return }
        activated = true
        await startLoading()?.value
    }

    func refresh() async {
        guard accountUID != nil else { return }
        actionError = nil
        await refreshSnapshot()
    }

    func invalidate() {
        guard accountUID != nil else { return }
        markDirty()
        if activated { _ = startLoading() }
    }

    func decide(_ request: FriendRequest, _ decision: FriendRequestDecision) async {
        guard accountUID != nil, requests.contains(where: { $0.id == request.id }),
            !busyIDs.contains(request.id)
        else { return }
        let generation = accountGeneration
        busyIDs.insert(request.id)
        actionError = nil
        error = nil
        defer {
            if accountGeneration == generation { busyIDs.remove(request.id) }
        }

        do {
            try await decideRequest(request.id, decision)
            guard accountGeneration == generation else { return }
            requests.removeAll { $0.id == request.id }
        } catch {
            guard accountGeneration == generation else { return }
            if !(error is CancellationError) {
                actionError = error.localizedDescription
                self.error = actionError
            }
        }

        // The decision wrapper can invalidate before returning. Fence that read too, and
        // refresh after failures because another device may already have resolved the row.
        await refreshSnapshot()
    }

    private func refreshSnapshot() async {
        guard accountUID != nil else { return }
        activated = true
        markDirty()
        await startLoading()?.value
    }

    private func markDirty() {
        revision &+= 1
        dirty = true
    }

    private func startLoading() -> Task<Void, Never>? {
        if let loadingTask { return loadingTask }
        guard let accountUID, dirty || !hasLoaded else { return nil }
        dirty = true
        isLoading = true
        error = actionError
        let generation = accountGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.readSnapshots(accountUID: accountUID, generation: generation)
        }
        loadingTask = task
        return task
    }

    private func readSnapshots(accountUID: Int32, generation: UInt64) async {
        defer {
            if accountGeneration == generation {
                loadingTask = nil
                isLoading = false
            }
        }
        while accountGeneration == generation, dirty {
            dirty = false
            let readRevision = revision
            do {
                let response = try await listRequests()
                guard accountGeneration == generation else { return }
                guard readRevision == revision else { continue }
                requests = response.requests.filter { request in
                    request.status == .pending
                        && (request.direction.map { $0 == .incoming }
                            ?? (request.to.uid == accountUID))
                }
                hasLoaded = true
                error = actionError
            } catch is CancellationError {
            } catch {
                guard accountGeneration == generation else { return }
                guard readRevision == revision else { continue }
                self.error = actionError ?? error.localizedDescription
            }
        }
    }
}
