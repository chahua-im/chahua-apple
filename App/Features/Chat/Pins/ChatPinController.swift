import ChahuaAPI
import Combine
import Foundation

/// Independent conversation pin snapshots, replaying live ingress over HTTP responses.
@MainActor
final class ChatPinController: ObservableObject {
    @Published private(set) var pinsByScope: [ConversationKey: [PinResponse]] = [:]
    @Published private(set) var loadingScopes = Set<ConversationKey>()
    @Published private(set) var failedScopes = Set<ConversationKey>()
    @Published private(set) var pendingByScope: [ConversationKey: Set<MessageID>] = [:]
    @Published private(set) var errorsByScope: [ConversationKey: String] = [:]

    @Published private(set) var savingOrder: [ConversationKey: UUID] = [:]
    // A broadcast can precede a delayed pinAdded or arrive during a list read.
    private var orders: [ConversationKey: (id: UUID, ranks: [String: Int])] = [:]
    private let apiClient: any ChahuaAPIClient
    private let onInvalidToken: @MainActor @Sendable () async -> Void
    private var generation = 0
    private var knownScopes = Set<ConversationKey>()
    private var loadedScopes = Set<ConversationKey>()
    private var loadTasks: [ConversationKey: Task<Void, Never>] = [:]
    private var loadIDs: [ConversationKey: UUID] = [:]
    private var refreshDirty = Set<ConversationKey>()
    private var snapshots: [UUID: Snapshot] = [:]
    // IDs are immutable: late add echoes must not resurrect removed pins/messages.
    private var removedPinIDs: [ConversationKey: Set<String>] = [:]
    private var deletedMessageIDs: [String: Set<MessageID>] = [:]
    private var expiryTask: Task<Void, Never>?

    private enum Change {
        case add(PinResponse)
        case remove(String)
        case update(MessageResponse)
        case delete(Set<MessageID>)
    }

    private struct Snapshot {
        let scope: ConversationKey
        var changes: [Change] = []
    }

    init(
        apiClient: any ChahuaAPIClient,
        onInvalidToken: @escaping @MainActor @Sendable () async -> Void
    ) {
        self.apiClient = apiClient
        self.onInvalidToken = onInvalidToken
    }

    deinit { expiryTask?.cancel() }

    func clearError(in scope: ConversationKey) {
        errorsByScope.removeValue(forKey: scope)
    }

    func load(chatID: String, threadID: String? = nil, force: Bool = false) async {
        let scope = ConversationKey(chatID: chatID, threadID: threadID)
        guard !chatID.isEmpty, !Task.isCancelled else { return }
        knownScopes.insert(scope)
        pruneExpired()
        if let task = loadTasks[scope] {
            if force { refreshDirty.insert(scope) }
            await task.value
            return
        }
        guard force || !loadedScopes.contains(scope) || failedScopes.contains(scope) else {
            return
        }
        let requestGeneration = generation
        let requestID = UUID()
        loadIDs[scope] = requestID
        loadingScopes.insert(scope)
        failedScopes.remove(scope)
        clearError(in: scope)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.loadIDs[scope] == requestID {
                    self.loadIDs.removeValue(forKey: scope)
                    self.loadTasks.removeValue(forKey: scope)
                    self.loadingScopes.remove(scope)
                }
            }
            repeat {
                self.refreshDirty.remove(scope)
                await self.loadSnapshot(
                    scope: scope, generation: requestGeneration, requestID: requestID)
            } while self.generation == requestGeneration && self.loadIDs[scope] == requestID
                && self.refreshDirty.contains(scope) && !Task.isCancelled
        }
        loadTasks[scope] = task
        await task.value
    }

    func pin(_ message: MessageResponse, threadID: String? = nil) async {
        let scope = ConversationKey(chatID: message.chatId, threadID: threadID)
        guard !scope.chatID.isEmpty, belongs(message, to: scope), !message.isDeleted,
            !pendingByScope[scope, default: []].contains(message.id), !Task.isCancelled
        else { return }
        pruneExpired()
        guard !deletedMessageIDs[scope.chatID, default: []].contains(message.id),
            !(pinsByScope[scope] ?? []).contains(where: { $0.message.id == message.id })
        else { return }
        knownScopes.insert(scope)
        let requestGeneration = generation
        let token = beginSnapshot(scope: scope)
        pendingByScope[scope, default: []].insert(message.id)
        clearError(in: scope)
        defer {
            snapshots.removeValue(forKey: token)
            if generation == requestGeneration { pendingByScope[scope]?.remove(message.id) }
        }
        do {
            let response = try await apiClient.createPin(
                chatID: scope.chatID, threadID: scope.threadID, messageID: message.id)
            try checkSession(requestGeneration)
            guard snapshots[token] != nil else { return }
            guard validScope(response, scope: scope), response.message.id == message.id else {
                throw APIError.unexpectedResponse
            }
            var candidate = [response]
            for change in snapshots[token]?.changes ?? [] { reduce(change, into: &candidate) }
            if let pin = normalized(candidate, scope: scope).first(where: { $0.id == response.id })
            {
                apply(.add(pin), scope: scope)
            }
        } catch {
            await report(
                error, scope: scope, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t pin message. Please try again."))
        }
    }

    func unpin(_ pin: PinResponse) async {
        let scope = ConversationKey(chatID: pin.chatId, threadID: pin.threadRootId)
        guard validScope(pin, scope: scope),
            !pendingByScope[scope, default: []].contains(pin.message.id), !Task.isCancelled
        else { return }
        let requestGeneration = generation
        knownScopes.insert(scope)
        pendingByScope[scope, default: []].insert(pin.message.id)
        clearError(in: scope)
        defer {
            if generation == requestGeneration { pendingByScope[scope]?.remove(pin.message.id) }
        }
        do {
            try await apiClient.deletePin(
                chatID: scope.chatID, threadID: scope.threadID, pinID: pin.id)
            try checkSession(requestGeneration)
            guard knownScopes.contains(scope) else { return }
            apply(.remove(pin.id), scope: scope)
        } catch {
            // Another member (or our websocket echo) can remove it before DELETE returns.
            if generation == requestGeneration, knownScopes.contains(scope), !Task.isCancelled,
                case APIError.http(status: 404, body: _) = error
            {
                apply(.remove(pin.id), scope: scope)
                return
            }
            await report(
                error, scope: scope, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t unpin message. Please try again."))
        }
    }

    func reorder(_ ids: [String], in scope: ConversationKey) async {
        guard savingOrder[scope] == nil, let pins = pinsByScope[scope],
            pins.count == ids.count, Set(ids) == Set(pins.map(\.id)), ids != pins.map(\.id)
        else { return }
        let token = UUID()
        let previous = orders[scope]?.id
        let requestGeneration = generation
        savingOrder[scope] = token
        defer { if savingOrder[scope] == token { savingOrder[scope] = nil } }
        do {
            let result = try await apiClient.reorderPins(
                .init(chatId: scope.chatID, threadRootId: scope.threadID, pinIds: ids))
            guard savingOrder[scope] == token, orders[scope]?.id == previous else { return }
            guard result.chatId == scope.chatID, result.threadRootId == scope.threadID,
                result.pinIds == ids
            else { throw APIError.unexpectedResponse }
            applyRealtimeEvent(.pinsReordered(result))
        } catch {
            guard savingOrder[scope] == token else { return }
            await report(
                error, scope: scope, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t reorder pinned messages. Try again."))
        }
    }

    func applyRealtimeEvent(_ event: RealtimeServerEvent) {
        switch event {
        case .pinsReordered(let order):
            let scope = ConversationKey(chatID: order.chatId, threadID: order.threadRootId)
            guard knownScopes.contains(scope), Set(order.pinIds).count == order.pinIds.count else {
                return
            }
            orders[scope] = (
                UUID(),
                Dictionary(
                    uniqueKeysWithValues: order.pinIds.enumerated().map {
                        ($0.element, $0.offset + 1)
                    })
            )
            pinsByScope[scope] = normalized(pinsByScope[scope] ?? [], scope: scope)
        case .pinAdded(let payload), .threadPinAdded(let payload):
            let scope = ConversationKey(chatID: payload.chatId, threadID: payload.threadRootId)
            guard matchesEventScope(event, threadID: scope.threadID), let pin = payload.pin,
                validScope(pin, scope: scope), pin.id == payload.pinId,
                pin.message.id == payload.messageId
            else { return }
            knownScopes.insert(scope)
            apply(.add(pin), scope: scope)
        case .pinRemoved(let payload), .threadPinRemoved(let payload):
            let scope = ConversationKey(chatID: payload.chatId, threadID: payload.threadRootId)
            guard matchesEventScope(event, threadID: scope.threadID),
                !scope.chatID.isEmpty, !payload.pinId.isEmpty
            else { return }
            if let existing = pinsByScope[scope]?.first(where: { $0.id == payload.pinId }),
                existing.message.id != payload.messageId
            {
                return
            }
            knownScopes.insert(scope)
            apply(.remove(payload.pinId), scope: scope)
        case .messageUpdated(let message), .messageDeleted(let message):
            let recalled: Bool
            if case .messageDeleted = event {
                recalled = true
            } else {
                recalled = message.isDeleted
            }
            if recalled && (message.threadInfo?.replyCount ?? 0) == 0 {
                applyToChat(.delete([message.id]), chatID: message.chatId)
            } else {
                applyToChat(
                    .update(recalled ? message.redactedForDeletion() : message),
                    chatID: message.chatId)
            }
        case .messagesBulkDeleted(let payload):
            applyToChat(.delete(Set(payload.messageIds)), chatID: payload.chatId)
        default:
            break
        }
    }

    func reconcileAfterReconnect(activeChatIDs: Set<String>) async {
        let scopes = knownScopes.union(activeChatIDs.map { ConversationKey(chatID: $0) })
        pruneExpired()
        await withTaskGroup(of: Void.self) { group in
            for scope in scopes {
                group.addTask {
                    await self.load(chatID: scope.chatID, threadID: scope.threadID, force: true)
                }
            }
        }
    }

    func invalidate(chatID: String) {
        for scope in knownScopes where scope.chatID == chatID {
            loadTasks.removeValue(forKey: scope)?.cancel()
            loadIDs.removeValue(forKey: scope)
            loadingScopes.remove(scope)
            refreshDirty.remove(scope)
            loadedScopes.remove(scope)
            failedScopes.remove(scope)
            orders[scope] = nil
            savingOrder[scope] = nil
            pinsByScope.removeValue(forKey: scope)
            pendingByScope.removeValue(forKey: scope)
            errorsByScope.removeValue(forKey: scope)
        }
        snapshots = snapshots.filter { $0.value.scope.chatID != chatID }
        knownScopes = knownScopes.filter { $0.chatID != chatID }
        scheduleExpiry()
    }

    func cancelLoads() {
        for task in loadTasks.values { task.cancel() }
        loadTasks.removeAll()
        loadIDs.removeAll()
        loadingScopes.removeAll()
        refreshDirty.removeAll()
    }

    func reset() {
        generation += 1
        cancelLoads()
        expiryTask?.cancel()
        expiryTask = nil
        orders.removeAll()
        savingOrder.removeAll()
        snapshots.removeAll()
        knownScopes.removeAll()
        loadedScopes.removeAll()
        removedPinIDs.removeAll()
        deletedMessageIDs.removeAll()
        pinsByScope.removeAll()
        failedScopes.removeAll()
        pendingByScope.removeAll()
        errorsByScope.removeAll()
    }

    private func loadSnapshot(
        scope: ConversationKey, generation requestGeneration: Int, requestID: UUID
    ) async {
        let token = beginSnapshot(scope: scope)
        defer { snapshots.removeValue(forKey: token) }
        do {
            try checkSession(requestGeneration)
            let initialOrder = orders[scope]?.id
            let response = try await apiClient.listPins(
                chatID: scope.chatID, threadID: scope.threadID)
            try checkSession(requestGeneration)
            guard loadIDs[scope] == requestID else { return }
            guard response.pins.allSatisfy({ validScope($0, scope: scope) }) else {
                throw APIError.unexpectedResponse
            }
            if orders[scope]?.id == initialOrder { orders[scope] = nil }
            var pins = response.pins
            for change in snapshots[token]?.changes ?? [] { reduce(change, into: &pins) }
            pinsByScope[scope] = normalized(pins, scope: scope)
            loadedScopes.insert(scope)
            failedScopes.remove(scope)
            scheduleExpiry()
        } catch {
            guard generation == requestGeneration, loadIDs[scope] == requestID,
                !(error is CancellationError), !Task.isCancelled
            else { return }
            failedScopes.insert(scope)
            await report(
                error, scope: scope, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t load pinned messages. Please try again."))
        }
    }

    private func beginSnapshot(scope: ConversationKey) -> UUID {
        let token = UUID()
        snapshots[token] = Snapshot(scope: scope)
        return token
    }

    // Messages can be pinned in both the main chat and their thread. Edits and
    // deletions affect both previews; pin add/remove events affect only one list.
    private func applyToChat(_ change: Change, chatID: String) {
        if case .delete(let ids) = change {
            deletedMessageIDs[chatID, default: []].formUnion(ids)
        }
        for scope in knownScopes where scope.chatID == chatID { apply(change, scope: scope) }
    }

    private func apply(_ change: Change, scope: ConversationKey) {
        guard !scope.chatID.isEmpty, knownScopes.contains(scope) else { return }
        for token in Array(snapshots.keys) where snapshots[token]?.scope == scope {
            snapshots[token]?.changes.append(change)
        }
        if case .remove(let id) = change { removedPinIDs[scope, default: []].insert(id) }
        var pins = pinsByScope[scope] ?? []
        reduce(change, into: &pins)
        pinsByScope[scope] = normalized(pins, scope: scope)
        scheduleExpiry()
    }

    private func reduce(_ change: Change, into pins: inout [PinResponse]) {
        switch change {
        case .add(let pin):
            // Duplicate broadcasts must not replace an already updated message preview.
            let scope = ConversationKey(chatID: pin.chatId, threadID: pin.threadRootId)
            guard isLive(pin, scope: scope, now: Date()),
                !pins.contains(where: { $0.id == pin.id })
            else { return }
            pins.removeAll { $0.message.id == pin.message.id }
            pins.append(pin)
        case .remove(let id):
            pins.removeAll { $0.id == id }
        case .update(let message):
            for index in pins.indices where pins[index].message.id == message.id {
                let pin = pins[index]
                pins[index] = PinResponse(
                    id: pin.id, chatId: pin.chatId, threadRootId: pin.threadRootId,
                    message: message, pinnedBy: pin.pinnedBy, pinnedAt: pin.pinnedAt,
                    expiresAt: pin.expiresAt, sortOrder: pin.sortOrder)
            }
        case .delete(let ids):
            pins.removeAll { ids.contains($0.message.id) }
        }
    }

    private func matchesEventScope(_ event: RealtimeServerEvent, threadID: String?) -> Bool {
        switch event {
        case .threadPinAdded, .threadPinRemoved: return threadID.flatMap { MessageID($0) } != nil
        default: return threadID == nil
        }
    }

    private func belongs(_ message: MessageResponse, to scope: ConversationKey) -> Bool {
        guard message.chatId == scope.chatID else { return false }
        // Main pins may reference replies. Thread pins accept their root or a
        // reply, matching the server's message_belongs_to_thread contract.
        guard let threadID = scope.threadID else { return true }
        return message.replyRootId == threadID || message.id.description == threadID
    }

    private func validScope(_ pin: PinResponse, scope: ConversationKey) -> Bool {
        !scope.chatID.isEmpty && !pin.id.isEmpty && pin.chatId == scope.chatID
            && pin.threadRootId == scope.threadID && belongs(pin.message, to: scope)
    }

    private func isLive(_ pin: PinResponse, scope: ConversationKey, now: Date) -> Bool {
        validScope(pin, scope: scope)
            && (!pin.message.isDeleted || (pin.message.threadInfo?.replyCount ?? 0) > 0)
            && (pin.expiresAt.map { $0 > now } ?? true)
            && !removedPinIDs[scope, default: []].contains(pin.id)
            && !deletedMessageIDs[scope.chatID, default: []].contains(pin.message.id)
    }

    private func normalized(_ pins: [PinResponse], scope: ConversationKey) -> [PinResponse] {
        let now = Date()
        var seenPinIDs = Set<String>()
        var seenMessageIDs = Set<MessageID>()
        return pins.filter {
            isLive($0, scope: scope, now: now)
        }.sorted {
            let left = orders[scope]?.ranks[$0.id] ?? $0.sortOrder ?? 0
            let right = orders[scope]?.ranks[$1.id] ?? $1.sortOrder ?? 0
            if left != right { return left < right }
            if $0.pinnedAt != $1.pinnedAt { return $0.pinnedAt > $1.pinnedAt }
            return $0.id > $1.id
        }.filter {
            seenPinIDs.insert($0.id).inserted && seenMessageIDs.insert($0.message.id).inserted
        }
    }

    private func pruneExpired() {
        let now = Date()
        for scope in Array(pinsByScope.keys) {
            pinsByScope[scope]?.removeAll { $0.expiresAt.map { $0 <= now } ?? false }
        }
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let next = pinsByScope.values.lazy.flatMap({ $0 }).compactMap(\.expiresAt).min()
        else { return }
        let delay = max(0, next.timeIntervalSinceNow)
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.pruneExpired()
        }
    }

    private func checkSession(_ requestGeneration: Int) throws {
        try Task.checkCancellation()
        guard generation == requestGeneration else { throw CancellationError() }
    }

    private func report(
        _ failure: Error, scope: ConversationKey, generation requestGeneration: Int, message: String
    ) async {
        guard generation == requestGeneration, knownScopes.contains(scope),
            !(failure is CancellationError), !Task.isCancelled
        else { return }
        errorsByScope[scope] = message
        if case APIError.invalidToken = failure { await onInvalidToken() }
    }
}
