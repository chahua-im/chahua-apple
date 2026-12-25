import ChahuaAPI
import Combine
import Foundation

nonisolated enum RealtimeConnectionStatus: Equatable, Sendable {
    case idle
    case connecting
    case connected
    case reconnecting
    case unavailable
}

/// One session socket shared by all windows; scene activity controls presence, not its lifetime.
@MainActor
final class RealtimeCoordinator: ObservableObject {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private let provider: any RealtimeConnectionProviding
    private let store: ChatStore
    private let onInvalidToken: @MainActor @Sendable () async -> Void
    private let sleep: Sleep
    private let jitter: @Sendable () -> Double
    private var uid: Int32?
    private var activeScenes = Set<UUID>()
    private var userIsActive = true
    private var generation = 0
    private var attempt = 0
    private var runner: Task<Void, Never>?
    private var reconnectDelay: Task<Void, Error>?
    private var networkOpportunity = true
    private var heartbeat: Task<Void, Never>?
    private var unreadProbe: Task<Void, Never>?
    private var unreadProbeSent = false
    private var stableConnection: Task<Void, Never>?
    private var pendingSend: Task<Void, Never>?
    private var pongDeadline: Task<Void, Never>?
    private var recovery: Task<Void, Never>?
    private var connection: (any RealtimeConnection)?
    private var appState: RealtimeAppState {
        !activeScenes.isEmpty && userIsActive ? .active : .inactive
    }
    private var awaitingPong = false
    private var failures = 0
    private var presentationFailures = 0
    private var shortLivedReconnects = 0
    private var hasConnected = false
    private var connectionIsStable = false
    private var presenceObservation: AnyCancellable?
    private var presenceWatchTask: Task<Void, Never>?
    private var nextPresenceRequestID: UInt64 = 0
    private var hasPresenceWatch = false
    private var conversationObservation: AnyCancellable?
    private var conversationWatchTask: Task<Void, Never>?
    private var nextConversationRequestID: UInt32 = 0
    private var unreadWatchPending = false
    // Lists publish their rows before the recovery task joins all work. Expose
    // readiness read-only so lifecycle consumers can distinguish those boundaries.
    private(set) var needsRecovery = false

    #if os(macOS)
        lazy var macActivityMonitor = MacAppActivityMonitor(
            // Native attachment/detachment can run during SwiftUI reconciliation.
            // Defer model publication one main-queue turn, preserving activity/frame order.
            onForegroundChanged: { [weak self] id, active in
                DispatchQueue.main.async { [weak self] in
                    self?.setSceneActive(id: id, active: active)
                }
            },
            onUserActivityChanged: { [weak self] active in
                DispatchQueue.main.async { [weak self] in
                    self?.setUserActive(active)
                }
            })
    #endif

    init(
        provider: any RealtimeConnectionProviding,
        store: ChatStore,
        onInvalidToken: @escaping @MainActor @Sendable () async -> Void,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...0.2) }
    ) {
        self.provider = provider
        self.store = store
        self.onInvalidToken = onInvalidToken
        self.sleep = sleep
        self.jitter = jitter
        presenceObservation = Publishers.Merge(
            store.presenceScopeChanges,
            store.presencePrivacyInvalidations
        ).sink { [weak self] _ in
            self?.schedulePresenceWatch()
        }
        conversationObservation = Publishers.Merge(
            store.conversationStateScopeChanges.map { false },
            store.conversationWatchInvalidations.map { true }
        ).sink { [weak self] includeUnread in
            self?.scheduleConversationWatches(includeUnread: includeUnread)
        }
    }

    private var sessionVerified = true

    func setSession(uid: Int32?, verified: Bool = true) {
        if self.uid == uid {
            guard sessionVerified != verified else { return }
            sessionVerified = verified
            store.setNetworkAuthorized(verified)
            if verified { startIfNeeded() } else { stop() }
            return
        }
        bindSession(uid: uid, verified: verified)
    }

    func restartAfterLocalDatabaseReset(uid: Int32) {
        guard self.uid == uid else { return }
        store.historyCache?.setSession(uid: nil)
        store.outgoingQueue.requestSession(uid: nil)
        bindSession(uid: uid, verified: sessionVerified)
    }

    private func bindSession(uid: Int32?, verified: Bool) {
        stop()
        self.uid = uid
        sessionVerified = verified
        failures = 0
        store.reset()
        store.historyCache?.setSession(uid: uid)
        store.setNetworkAuthorized(verified)
        store.outgoingQueue.requestSession(uid: uid)
        startIfNeeded()
    }

    func setNetworkOpportunity(_ available: Bool, restored: Bool) {
        networkOpportunity = available
        // Interrupt only a sleeping retry. Live sockets and active handshakes
        // are not replaced on a path hint.
        if restored || !available { reconnectDelay?.cancel() }
        if available {
            startIfNeeded()
            if restored { store.recoverUnreadSync() }
            if connection != nil, needsRecovery { startRecovery(generation: generation) }
        }
    }

    func setSceneActive(id: UUID, active: Bool) {
        let previousAppState = appState
        let wasActive = !activeScenes.isEmpty
        if active { activeScenes.insert(id) } else { activeScenes.remove(id) }
        let isActive = !activeScenes.isEmpty
        guard wasActive != isActive else { return }
        store.setForegroundActive(isActive)
        if previousAppState != appState, let connection {
            enqueuePresence(
                .appState(appState), on: connection, generation: generation, attempt: attempt)
        }
        if isActive { schedulePresenceWatch() }
        scheduleConversationWatches(includeUnread: true)
        if isActive {
            if store.syncMode == .active { needsRecovery = true }
            // Healthy legacy sockets need this too: archiving a request on another
            // device has no event. Recovery already refreshes social resources.
            if !needsRecovery { store.socialInvalidations.send(()) }
            store.replayPendingReads()
            presentationFailures = 0
            shortLivedReconnects = 0
            if uid != nil, connection == nil {
                store.setRealtimeStatus(.reconnecting)
            }
            startIfNeeded()
            if connection != nil, needsRecovery { startRecovery(generation: generation) }
        } else {
            // Match the PWA's visibility/focus contract: inactive presence permits push
            // notifications while retaining event delivery and stateful heartbeats.
            // iOS may suspend the process; resume uses the same timeout/reconnect path,
            // not an intentional disconnect or background-execution entitlement.
            recovery?.cancel()
            recovery = nil
            store.cancelRealtimeRecovery()
        }
    }

    func setUserActive(_ active: Bool) {
        let previousAppState = appState
        userIsActive = active
        guard previousAppState != appState, let connection else { return }
        enqueuePresence(
            .appState(appState), on: connection, generation: generation, attempt: attempt)
    }

    func removeScene(id: UUID) { setSceneActive(id: id, active: false) }

    private func startIfNeeded() {
        guard networkOpportunity, sessionVerified, runner == nil, let uid else { return }
        let currentGeneration = generation
        if store.state.realtimeStatus == .idle { store.setRealtimeStatus(.connecting) }
        runner = Task { [weak self] in
            await self?.run(uid: uid, generation: currentGeneration)
        }
    }

    private func run(uid: Int32, generation currentGeneration: Int) async {
        defer { if generation == currentGeneration { runner = nil } }
        while networkOpportunity, generation == currentGeneration, !Task.isCancelled {
            attempt += 1
            let currentAttempt = attempt
            let isReconnect = hasConnected
            var opened = false
            store.beginUnreadSyncAttempt()
            do {
                // Opening authenticates only. Read activity after the asynchronous
                // handshake so a focus change during opening cannot advertise active.
                let socket = try await provider.openRealtimeConnection(unreadSync: 1)
                guard generation == currentGeneration, !Task.isCancelled else {
                    await socket.close()
                    return
                }
                connection = socket
                store.beginMessageSyncAttempt(currentAttempt, socket: socket)
                opened = true
                hasConnected = true
                connectionIsStable = false
                presentationFailures = 0
                needsRecovery = true
                store.setRealtimeStatus(.connected)
                enqueuePresence(
                    .appState(appState), on: socket, generation: currentGeneration,
                    attempt: currentAttempt)
                schedulePresenceWatch()
                startUnreadProbe(socket, generation: currentGeneration, attempt: currentAttempt)
                startHeartbeat(socket, generation: currentGeneration, attempt: currentAttempt)
                startStableReset(generation: currentGeneration, attempt: currentAttempt)
                startRecovery(generation: currentGeneration)
                while generation == currentGeneration && !Task.isCancelled {
                    let event = try await socket.receive()
                    guard generation == currentGeneration, attempt == currentAttempt,
                        !Task.isCancelled
                    else { break }
                    if case .messageSyncHello(let version) = event {
                        guard version == 1, store.syncMode == .pending else {
                            throw MessageSyncStreamError.unexpectedFrame
                        }
                        try await store.startMessageSync()
                        // The unread hello may be next. MessageSync confirmation
                        // says nothing about support for unread sync on this socket.
                        continue
                    }
                    if store.syncMode == .pending { store.useLegacyRealtime() }
                    if case .unreadSyncHello(let version) = event {
                        guard store.unreadSyncMode == .pending else {
                            throw MessageSyncStreamError.unexpectedFrame
                        }
                        finishUnreadNegotiation(confirmed: version == 1)
                        continue
                    }
                    // All recognized hello frames precede ordinary frames.
                    if store.unreadSyncMode == .pending {
                        finishUnreadNegotiation(confirmed: false)
                    }
                    switch event {
                    case .messageSyncHello, .messageSyncBatch, .messageSyncReady, .messageSyncReset,
                        .messageSyncRevoked, .messageSyncPageResult, .messageSyncResumed,
                        .threadDiscoverySnapshot:
                        try await store.applyMessageSync(event, currentUserID: uid)
                    case .pong:
                        awaitingPong = false
                        pongDeadline?.cancel()
                        pongDeadline = nil
                    default:
                        await store.applyRealtimeEvent(event, currentUserID: uid)
                    }
                    guard generation == currentGeneration, attempt == currentAttempt,
                        !Task.isCancelled
                    else { return }
                }
            } catch {
                guard generation == currentGeneration, !Task.isCancelled else { return }
                AppDiagnostics.shared.record(
                    .realtime, "connection ended opened=\(opened) \(AppDiagnostics.failure(error))")
                if case APIError.invalidToken = error {
                    stop()
                    await onInvalidToken()
                    return
                }
            }
            guard generation == currentGeneration, !Task.isCancelled else { return }
            store.historyCache?.setSocketAttempt(nil)
            store.endMessageSyncAttempt()
            store.endUnreadSyncAttempt()
            unreadProbe?.cancel()
            unreadProbe = nil
            unreadProbeSent = false
            recovery?.cancel()
            recovery = nil
            if !activeScenes.isEmpty {
                if !opened {
                    presentationFailures += 1
                } else if isReconnect, !connectionIsStable {
                    // An authenticated handshake is not proof of a healthy connection.
                    // Repeated short reconnects must eventually warn, without counting
                    // the original established socket dropping as a failed recovery.
                    shortLivedReconnects += 1
                }
            }
            store.setRealtimeStatus(
                presentationFailures >= 3 || shortLivedReconnects >= 3
                    ? .unavailable : .reconnecting)
            heartbeat?.cancel()
            stableConnection?.cancel()
            pendingSend?.cancel()
            pongDeadline?.cancel()
            presenceWatchTask?.cancel()
            presenceWatchTask = nil
            hasPresenceWatch = false
            conversationWatchTask?.cancel()
            conversationWatchTask = nil
            unreadWatchPending = false
            store.clearConversationWatches()
            heartbeat = nil
            stableConnection = nil
            pendingSend = nil
            pongDeadline = nil
            awaitingPong = false
            let disconnected = connection
            connection = nil
            await disconnected?.close()
            guard networkOpportunity, generation == currentGeneration, !Task.isCancelled else {
                return
            }
            let seconds = min(30.0, pow(2.0, Double(min(failures, 5))))
            failures += 1
            let delay = min(30.0, seconds * (1 + min(0.2, max(0, jitter()))))
            let waiting = Task { [sleep] in try await sleep(.seconds(delay)) }
            reconnectDelay = waiting
            do { try await waiting.value } catch {
                guard waiting.isCancelled else { return }
            }
            guard generation == currentGeneration, !Task.isCancelled else { return }
            reconnectDelay = nil
        }
    }

    private func finishUnreadNegotiation(confirmed: Bool) {
        unreadProbe?.cancel()
        unreadProbe = nil
        store.negotiateUnreadSync(active: confirmed)
        if !confirmed { scheduleConversationWatches(includeUnread: true) }
    }

    private func startUnreadProbe(
        _ socket: any RealtimeConnection, generation currentGeneration: Int,
        attempt currentAttempt: Int
    ) {
        // Legacy servers may send nothing until prompted. A pong is an ordered
        // fallback boundary even if the old server has no presence scope.
        unreadProbe = Task { [weak self, sleep] in
            do { try await sleep(.milliseconds(250)) } catch { return }
            guard let self, !Task.isCancelled, self.generation == currentGeneration,
                self.attempt == currentAttempt, self.store.unreadSyncMode == .pending
            else { return }
            self.enqueuePresence(
                .negotiationPing, on: socket, generation: currentGeneration, attempt: currentAttempt
            )
        }
    }

    /// Coalesce a list's appearance callbacks without cancelling a transport send.
    private func schedulePresenceWatch() {
        guard presenceWatchTask == nil else { return }
        presenceWatchTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.presenceWatchTask = nil
            guard self.uid != nil, let socket = self.connection else { return }
            // Receiving other users' presence does not advertise this session as active.
            let scope = self.store.presenceScope
            guard !scope.isEmpty || self.hasPresenceWatch else { return }
            self.hasPresenceWatch = !scope.isEmpty
            self.nextPresenceRequestID += 1
            let requestID = self.nextPresenceRequestID
            self.store.beginPresenceRequest(requestID)
            self.enqueuePresence(
                .watch(requestID, scope), on: socket,
                generation: self.generation, attempt: self.attempt)
        }
    }

    /// Share the ordered send queue with presence and heartbeats. A local read
    /// republishes the scope with a new ID so an older snapshot cannot undo it.
    private func scheduleConversationWatches(includeUnread: Bool = false) {
        guard store.unreadSyncMode == .legacy else { return }
        unreadWatchPending = unreadWatchPending || includeUnread
        guard conversationWatchTask == nil else { return }
        conversationWatchTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.conversationWatchTask = nil
            guard self.uid != nil, let socket = self.connection,
                self.store.unreadSyncMode == .legacy
            else { return }
            let active = !self.activeScenes.isEmpty
            if self.unreadWatchPending {
                self.unreadWatchPending = false
                self.nextConversationRequestID &+= 1
                let requestID = self.nextConversationRequestID
                self.store.beginConversationUnreadWatch(requestID: requestID)
                #if os(macOS)
                    // Dock badges stay live with no windows. On iOS, keep the
                    // existing foreground-only app-icon subscription policy.
                    let appBadge = true
                #else
                    let appBadge = active
                #endif
                self.enqueuePresence(
                    .unread(requestID, ChatStore.unreadSummaryViews, appBadge),
                    on: socket, generation: self.generation, attempt: self.attempt)
            }
            self.nextConversationRequestID &+= 1
            let requestID = self.nextConversationRequestID
            let scope = active ? self.store.conversationStateScope : []
            self.store.beginConversationStatesWatch(requestID: requestID)
            self.enqueuePresence(
                .conversationStates(requestID, scope), on: socket,
                generation: self.generation, attempt: self.attempt)
        }
    }

    private enum PresenceFrame {
        case appState(RealtimeAppState)
        case ping
        case negotiationPing
        case watch(UInt64, PresenceScope)
        case unread(UInt32, [ConversationView], Bool)
        case conversationStates(UInt32, [ConversationRef])
    }

    /// Serialize state changes with pings. Cancelling a transport send closes its
    /// socket, so focus transitions must enqueue rather than cancel pending sends.
    @discardableResult
    private func enqueuePresence(
        _ frame: PresenceFrame,
        on socket: any RealtimeConnection,
        generation currentGeneration: Int,
        attempt currentAttempt: Int
    ) -> Task<Void, Never> {
        let previous = pendingSend
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled,
                self.generation == currentGeneration, self.attempt == currentAttempt,
                self.connection != nil
            else { return }
            do {
                switch frame {
                case .appState(let state):
                    try await socket.sendAppState(state)
                case .watch(let requestID, let scope):
                    guard scope.isEmpty || self.store.isCurrentPresenceRequest(requestID) else {
                        return
                    }
                    try await socket.sendWatchPresence(
                        requestID: requestID, userIDs: scope.userIDs, chatIDs: scope.chatIDs)
                case .unread(let requestID, let views, let appBadge):
                    try await socket.sendWatchConversationUnread(
                        requestID: requestID, views: views, appBadge: appBadge)
                case .conversationStates(let requestID, let conversations):
                    try await socket.sendWatchConversationStates(
                        requestID: requestID, conversations: conversations)
                case .negotiationPing:
                    guard self.store.unreadSyncMode == .pending, !self.awaitingPong else { return }
                    self.unreadProbeSent = true
                    try await socket.sendPing(state: self.appState)
                case .ping:
                    // A simultaneous heartbeat must never reset an outstanding
                    // deadline; both timers can wake together after suspension.
                    guard !self.awaitingPong else {
                        await socket.close()
                        return
                    }
                    self.armPongDeadline(
                        socket, generation: currentGeneration, attempt: currentAttempt)
                    // Check the outstanding startup probe instead of sending
                    // a second ping while the first is still unanswered.
                    if self.store.unreadSyncMode != .pending || !self.unreadProbeSent {
                        try await socket.sendPing(state: self.appState)
                    }
                }
            } catch {
                AppDiagnostics.shared.record(.realtime, "send \(AppDiagnostics.failure(error))")
                await socket.close()
            }
        }
        pendingSend = task
        return task
    }

    private func startRecovery(generation currentGeneration: Int) {
        guard recovery == nil, networkOpportunity, uid != nil, !activeScenes.isEmpty else { return }
        recovery = Task { [weak self] in
            guard let self, !Task.isCancelled, self.generation == currentGeneration,
                !self.activeScenes.isEmpty
            else { return }
            defer {
                if self.generation == currentGeneration, !Task.isCancelled { self.recovery = nil }
            }
            self.store.replayPendingReads()
            self.store.recoverUnreadSync()
            // Request/profile/block resources are not replayed by the websocket. Refresh
            // mounted social destinations alongside conversation recovery after an outage.
            self.store.socialInvalidations.send(())
            async let lists: Void = self.refreshListsAfterReconnect()
            async let messages: Void = self.store.reconcileTimelinesAfterResume()
            _ = await (lists, messages)
            guard !Task.isCancelled, self.generation == currentGeneration, self.networkOpportunity
            else { return }
            self.needsRecovery = false
        }
    }

    private func refreshListsAfterReconnect() async {
        await store.refreshConversationListsAfterReconnect()
    }

    private func startStableReset(generation currentGeneration: Int, attempt currentAttempt: Int) {
        stableConnection?.cancel()
        stableConnection = Task { [weak self, sleep] in
            do { try await sleep(.seconds(5)) } catch { return }
            guard let self, !Task.isCancelled,
                self.generation == currentGeneration, self.attempt == currentAttempt
            else { return }
            self.failures = 0
            self.connectionIsStable = true
            self.shortLivedReconnects = 0
        }
    }

    private func armPongDeadline(
        _ socket: any RealtimeConnection, generation currentGeneration: Int,
        attempt currentAttempt: Int
    ) {
        awaitingPong = true
        pongDeadline?.cancel()
        pongDeadline = Task { [weak self, sleep] in
            do { try await sleep(.seconds(10)) } catch { return }
            guard let self, !Task.isCancelled, self.generation == currentGeneration,
                self.attempt == currentAttempt, self.awaitingPong
            else { return }
            await socket.close()
        }
    }

    private func startHeartbeat(
        _ socket: any RealtimeConnection, generation currentGeneration: Int,
        attempt currentAttempt: Int
    ) {
        heartbeat?.cancel()
        heartbeat = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(.seconds(10)) } catch { return }
                guard let self, !Task.isCancelled, self.generation == currentGeneration,
                    self.attempt == currentAttempt
                else { return }
                await self.enqueuePresence(
                    .ping, on: socket, generation: currentGeneration, attempt: currentAttempt
                ).value
            }
        }
    }

    private func stop() {
        store.historyCache?.setSocketAttempt(nil)
        store.endMessageSyncAttempt()
        store.endUnreadSyncAttempt()
        unreadProbe?.cancel()
        unreadProbe = nil
        unreadProbeSent = false
        generation += 1
        runner?.cancel()
        reconnectDelay?.cancel()
        reconnectDelay = nil
        heartbeat?.cancel()
        stableConnection?.cancel()
        pendingSend?.cancel()
        pongDeadline?.cancel()
        recovery?.cancel()
        presenceWatchTask?.cancel()
        presenceWatchTask = nil
        hasPresenceWatch = false
        conversationWatchTask?.cancel()
        conversationWatchTask = nil
        unreadWatchPending = false
        store.clearConversationWatches()
        needsRecovery = false
        runner = nil
        heartbeat = nil
        stableConnection = nil
        pendingSend = nil
        pongDeadline = nil
        recovery = nil
        store.cancelRealtimeRecovery()
        if let connection {
            // Only session teardown closes intentionally; no racing inactive send.
            Task { await connection.close() }
        }
        connection = nil
        awaitingPong = false
        presentationFailures = 0
        shortLivedReconnects = 0
        hasConnected = false
        connectionIsStable = false
        store.setRealtimeStatus(.idle)
    }
}
