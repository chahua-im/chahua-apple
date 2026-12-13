import ChahuaAPI
import Foundation

/// One live unread projection per account, independent of all windows and list pages.
@MainActor
final class AccountUnreadStore {
    enum Mode { case disconnected, pending, legacy, active }

    struct Badges {
        let summaries: [ConversationUnreadSummary]
        let icon: Int64?
        let back: MainUnreadSnapshot?
    }

    struct Mutation {
        let scope: ConversationRef
        let state: UnreadState?
        let rewound: Bool
    }

    private struct Revisions {
        var shared: Int64 = -1
        var message: Int64 = -1
        var reaction: Int64 = -1
        var receipt: Int64 = -1
    }

    private struct Arrival {
        var published = false
        var eligible = false
        var counted = false
        var attention = false
    }

    private struct Reaction: Hashable {
        let message: MessageID
        let actor: Int32
        let at: Date
    }

    private struct Activity {
        var arrivals: [MessageID: Arrival] = [:]
        var reactions: [Reaction: Bool] = [:]
        var deleted = Set<MessageID>()
        var limited = false
    }

    private struct Scan {
        var seen = Set<ConversationRef>()
        var touched = Set<ConversationRef>()
        var pending = Set<ConversationRef>()
        var enumerated = false
    }

    private struct Waiter {
        let scope: ConversationRef
        let continuation: CheckedContinuation<UnreadState?, Error>
    }

    private static let maximum: Int64 = 1000
    private static let batchSize = 100
    private static let distantMute = Date(timeIntervalSince1970: 253_402_300_799)

    private let snapshot: @MainActor (ConversationRef?) async throws -> UnreadSnapshotResponse
    private let selection: @MainActor ([ConversationRef]) async throws -> UnreadStatesResponse
    private let publishStates: @MainActor ([Mutation]) -> Void
    private let publishBadges: @MainActor (Badges) -> Void
    private var epoch = 0
    private var scan: Scan?
    private var snapshotTask: Task<Void, Never>?
    private var repairTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var fetchFailures = 0
    private var publicationTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var expiry: Date?
    private var mayRepair = false
    private var summary: [UnreadCollection]?
    private var summaryDirty = false
    private var badgesDirty = false
    private var invalidatedSummary = false
    private var settings: ChatSettings?
    private var defaults: NotificationSettingsResponse?
    private var states: [ConversationRef: UnreadState] = [:]
    private var missing = Set<ConversationRef>()
    private var watched = Set<ConversationRef>()
    private var revoked = Set<String>()
    private var activity: [ConversationRef: Activity] = [:]
    private var revisions: [ConversationRef: Revisions] = [:]
    private var flight = Set<ConversationRef>()
    private var dirty = Set<ConversationRef>()
    private var changes: [ConversationRef: Mutation] = [:]
    private var waiters: [UUID: Waiter] = [:]
    private var negotiations: [UUID: CheckedContinuation<Bool, Error>] = [:]
    private(set) var mode: Mode = .disconnected
    var connectionRevision: Int { epoch }

    init(
        snapshot: @escaping @MainActor (ConversationRef?) async throws -> UnreadSnapshotResponse,
        selection: @escaping @MainActor ([ConversationRef]) async throws -> UnreadStatesResponse,
        publishStates: @escaping @MainActor ([Mutation]) -> Void,
        publishBadges: @escaping @MainActor (Badges) -> Void
    ) {
        self.snapshot = snapshot
        self.selection = selection
        self.publishStates = publishStates
        self.publishBadges = publishBadges
    }

    func begin() {
        end()
        mode = .pending
    }

    func negotiate(active: Bool, canRepair: Bool) {
        mode = active ? .active : .legacy
        finishNegotiations(.success(active))
        guard active else { return }
        mayRepair = canRepair
        refresh()
    }

    func confirmed() async throws -> Bool {
        try Task.checkCancellation()
        guard mode == .pending else { return mode == .active }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { negotiations[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.negotiations.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func finishNegotiations(_ result: Result<Bool, Error>) {
        let pending = negotiations
        negotiations.removeAll()
        for waiter in pending.values { waiter.resume(with: result) }
    }

    func end() {
        epoch += 1
        mode = .disconnected
        snapshotTask?.cancel()
        snapshotTask = nil
        repairTask?.cancel()
        repairTask = nil
        retryTask?.cancel()
        retryTask = nil
        fetchFailures = 0
        publicationTask?.cancel()
        publicationTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        expiry = nil
        mayRepair = false
        scan = nil
        summary = nil
        summaryDirty = false
        badgesDirty = false
        invalidatedSummary = false
        states.removeAll()
        missing.removeAll()
        revoked.removeAll()
        activity.removeAll()
        revisions.removeAll()
        flight.removeAll()
        dirty.removeAll()
        changes.removeAll()
        finishNegotiations(.failure(CancellationError()))
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values { waiter.continuation.resume(throwing: CancellationError()) }
    }

    func reset() {
        end()
        watched.removeAll()
        settings = nil
        defaults = nil
    }

    func resume() {
        guard mode == .active else { return }
        mayRepair = true
        scheduleRepair()
    }

    /// Re-enumerate if a setting affects what can appear in the sparse scan, or
    /// recover a failed scan on foreground. Retain live and selective projections
    /// while enumerating; a page never overwrites a key touched after scan start.
    func refresh(replacing: Bool = false) {
        guard mode == .active else { return }
        if replacing {
            snapshotTask?.cancel()
            snapshotTask = nil
            invalidatedSummary = true
            scheduleBadges()
        }
        guard snapshotTask == nil, replacing || scan?.enumerated != true else {
            scheduleRepair()
            return
        }
        scan = .init(touched: dirty.union(flight), pending: dirty.union(flight))
        let request = epoch
        snapshotTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if request == epoch, !Task.isCancelled { snapshotTask = nil }
            }
            do {
                var after: ConversationRef?
                repeat {
                    let page = try await snapshot(after)
                    try Task.checkCancellation()
                    guard request == epoch else { return }
                    if after == nil {
                        guard let collections = page.collections else {
                            throw APIError.unexpectedResponse
                        }
                        summary = collections
                        invalidatedSummary = false
                        scheduleBadges()
                    }
                    for value in page.contributions {
                        let key = value.conversation
                        scan?.seen.insert(key)
                        guard scan?.touched.contains(key) == false, !revoked.contains(key.chatId)
                        else { continue }
                        install(
                            value, shared: page.sharedRevision, personal: page.personalRevision,
                            at: key)
                    }
                    if page.complete {
                        if dirty.isEmpty { fetchFailures = 0 }
                        finishEnumeration()
                        return
                    }
                    guard let next = page.nextAfter, next != after else {
                        throw APIError.unexpectedResponse
                    }
                    after = next
                } while true
            } catch {
                guard request == epoch, !Task.isCancelled else { return }
                AppDiagnostics.shared.record(
                    .realtime, "unread snapshot \(AppDiagnostics.failure(error))")
                retry(after: error)
            }
        }
    }

    private func finishEnumeration() {
        guard var current = scan else { return }
        for key in Array(states.keys)
        where !current.seen.contains(key) && !current.touched.contains(key) {
            guard let value = states[key], Self.contributes(value) else { continue }
            // Sparse omission is not access denial or an authoritative read cursor.
            states.removeValue(forKey: key)
            summaryDirty = true
            if watched.contains(key) { dirty.insert(key) }
        }
        current.enumerated = true
        scan = current
        scheduleExpiry()
        for key in watched where !isReady(key) && !flight.contains(key) { dirty.insert(key) }
        scheduleRepair()
        scheduleBadges()
    }

    func watch(_ scopes: [ConversationRef]) {
        watched = Set(scopes)
        guard mode == .active else { return }
        for key in watched where !isReady(key) && !flight.contains(key) { dirty.insert(key) }
        scheduleRepair()
    }

    func value(_ scope: ConversationRef) -> UnreadState? { states[scope] }

    func ensure(_ scope: ConversationRef) {
        guard mode == .active, !isReady(scope), !flight.contains(scope) else { return }
        dirty.insert(scope)
        scheduleRepair()
    }

    func isReady(_ scope: ConversationRef) -> Bool {
        mode == .active && (!dirty.contains(scope) && !flight.contains(scope))
            && (states[scope] != nil || missing.contains(scope) || revoked.contains(scope.chatId))
    }

    func read(_ scope: ConversationRef, fresh: Bool) async throws -> UnreadState? {
        guard mode == .active else { throw CancellationError() }
        try Task.checkCancellation()
        if revoked.contains(scope.chatId) || (!fresh && isReady(scope)) { return states[scope] }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                waiters[id] = .init(scope: scope, continuation: $0)
                if !flight.contains(scope) { dirty.insert(scope) }
                scheduleRepair()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: id)?.continuation.resume(
                    throwing: CancellationError())
            }
        }
    }

    func invalidate(_ scope: ConversationRef) {
        guard mode == .active, !revoked.contains(scope.chatId) else { return }
        touch(scope, repair: true)
        scheduleRepair()
    }

    func invalidateChat(_ chatID: String, restore: Bool = false) {
        guard mode == .active else { return }
        if restore { revoked.remove(chatID) }
        invalidate(.init(chatId: chatID))
        for key in states.keys where key.chatId == chatID && key.threadId != nil { invalidate(key) }
        for key in watched where key.chatId == chatID && key.threadId != nil { invalidate(key) }
    }

    func revoke(_ chatID: String) {
        guard mode == .active else { return }
        revoked.insert(chatID)
        let keys = Set(states.keys.filter { $0.chatId == chatID })
            .union(watched.filter { $0.chatId == chatID })
            .union(flight.filter { $0.chatId == chatID })
            .union(dirty.filter { $0.chatId == chatID })
        for key in keys {
            touch(key, repair: false)
            dirty.remove(key)
            scan?.pending.remove(key)
            activity.removeValue(forKey: key)
            replace(nil, at: key, missing: true)
            resolve(key, with: .success(nil))
        }
        scheduleExpiry()
        scheduleBadges()
    }

    private func touch(_ key: ConversationRef, repair: Bool) {
        let enumerating = scan?.enumerated == false
        if enumerating {
            scan?.touched.insert(key)
            scan?.pending.insert(key)
        }
        // A revisionless event can be absent from an overlapping response even
        // if that response has newer personal/shared revisions for other keys.
        if enumerating || repair || flight.contains(key) { dirty.insert(key) }
    }

    private func scheduleRepair() {
        guard mayRepair, repairTask == nil, !dirty.isEmpty else { return }
        let request = epoch
        repairTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if request == epoch { repairTask = nil }
            }
            do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
            while !dirty.isEmpty, !Task.isCancelled {
                // Interactive reads and watched rows take precedence over background repairs.
                var batch = Set<ConversationRef>()
                for waiter in waiters.values where dirty.contains(waiter.scope) {
                    batch.insert(waiter.scope)
                    if batch.count == Self.batchSize { break }
                }
                for key in dirty {
                    if batch.count == Self.batchSize { break }
                    batch.insert(key)
                }
                flight = batch
                dirty.subtract(batch)
                let response: UnreadStatesResponse
                do {
                    response = try await selection(Array(batch))
                } catch {
                    guard request == epoch, !Task.isCancelled else { return }
                    flight.removeAll()
                    dirty.formUnion(batch.filter { !self.revoked.contains($0.chatId) })
                    for key in batch { resolve(key, with: .failure(error)) }
                    AppDiagnostics.shared.record(
                        .realtime, "unread states \(AppDiagnostics.failure(error))")
                    retry(after: error)
                    return
                }
                guard request == epoch, !Task.isCancelled else { return }
                flight.removeAll()
                var values = [ConversationRef: UnreadState]()
                for state in response.states where batch.contains(state.conversation) {
                    values[state.conversation] = state
                }
                for key in batch where !dirty.contains(key) && !revoked.contains(key.chatId) {
                    scan?.touched.insert(key)
                    scan?.pending.remove(key)
                    install(
                        values[key], shared: response.sharedRevision,
                        personal: response.personalRevision, at: key)
                    resolve(key, with: .success(states[key]))
                }
                scheduleExpiry()
                scheduleBadges()
            }
            if scan?.enumerated == true { fetchFailures = 0 }
        }
    }

    private func retry(after error: Error) {
        let earliest: Date?
        switch error {
        case APIError.retryableHTTP(_, _, let at):
            earliest = at
        case APIError.transport, APIError.unavailable:
            earliest = nil
        case APIError.http(let status, _)
        where status == 408 || status == 429 || (500...599).contains(status):
            earliest = nil
        default:
            return
        }
        guard retryTask == nil, fetchFailures < 3 else { return }
        let delay = max(Double(1 << fetchFailures), earliest?.timeIntervalSinceNow ?? 0)
        fetchFailures += 1
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            retryTask = nil
            refresh()
            scheduleRepair()
        }
    }

    private func resolve(_ scope: ConversationRef, with result: Result<UnreadState?, Error>) {
        let matching = waiters.filter { $0.value.scope == scope }
        for (id, waiter) in matching {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume(with: result)
        }
    }

    private func install(
        _ incoming: UnreadState?, shared: Int64, personal: Int64, at scope: ConversationRef
    ) {
        var stamp = revisions[scope] ?? .init()
        let old = states[scope]
        guard let incoming else {
            guard shared >= stamp.shared, personal >= max(stamp.message, stamp.reaction) else {
                return
            }
            stamp.shared = shared
            stamp.message = personal
            stamp.reaction = personal
            revisions[scope] = stamp
            activity.removeValue(forKey: scope)
            replace(nil, at: scope, missing: true)
            return
        }
        var next = Projection(incoming)
        if shared < stamp.shared, let old {
            next.archived = old.archived
            next.muted = old.muted
            next.muteUntil = old.mutedUntil
            next.muteOverride = old.muteOverride
            next.subscribed = old.subscribed
        } else {
            stamp.shared = shared
        }
        var journal = activity[scope]
        if personal < stamp.message, let old {
            next.cursor = old.lastReadMessageId
            next.count = old.unreadMessageCount
            next.mention = old.hasUnreadMention
        } else {
            stamp.message = max(stamp.message, personal)
            if var arrivals = journal?.arrivals {
                arrivals = arrivals.filter { Self.after($0.key, next.cursor) }
                for (id, var arrival) in arrivals {
                    arrival.counted = false
                    arrival.eligible = next.count > 0 && arrival.eligible
                    arrival.attention = next.mention && arrival.attention
                    arrivals[id] = arrival
                }
                journal?.arrivals = arrivals
            }
        }
        if personal < stamp.reaction, let old {
            next.reactionsAt = old.reactionsReadAt
            next.reaction = old.hasUnreadReaction
        } else {
            stamp.reaction = max(stamp.reaction, personal)
            if let reactions = journal?.reactions {
                journal?.reactions = reactions.filter {
                    Self.after($0.key.at, next.reactionsAt) && (next.reaction || !$0.value)
                }
            }
        }
        revisions[scope] = stamp
        activity[scope] = journal
        if next.muted, let until = next.muteUntil,
            defaults != nil || next.muteOverride != nil
        {
            let now = Date()
            if until <= now { next.muted = effectiveMute(next, now: now) }
        }
        replace(next.value, at: scope)
        if let until = next.muteUntil, until > Date(), until < Self.distantMute,
            expiry.map({ until < $0 }) ?? true
        {
            scheduleExpiry(at: until)
        }
    }

    private func replace(
        _ next: UnreadState?, at key: ConversationRef, missing absent: Bool = false,
        rewound: Bool = false
    ) {
        let wasMissing = missing.contains(key)
        if absent { missing.insert(key) } else { missing.remove(key) }
        let old = states[key]
        states[key] = next
        guard old != next || wasMissing != absent || rewound else { return }
        changes[key] = .init(
            scope: key, state: next, rewound: rewound || changes[key]?.rewound == true)
        if old.map(Self.contributes) == true || next.map(Self.contributes) == true {
            summaryDirty = true
            badgesDirty = true
        }
        schedulePublication()
    }

    private func patch(_ key: ConversationRef, _ update: (inout Projection) -> Void) {
        guard let old = states[key] else { return }
        var next = Projection(old)
        update(&next)
        replace(next.value, at: key)
    }

    func applySettings(_ settings: ChatSettings) {
        let previous = self.settings
        self.settings = settings
        guard mode == .active else { return }
        if previous?.showMembershipMessages != settings.showMembershipMessages {
            refresh(replacing: true)
        }
        if previous?.showUnreadMessageCount != settings.showUnreadMessageCount { scheduleBadges() }
    }

    func applyDefaults(_ defaults: NotificationSettingsResponse?) {
        guard self.defaults != defaults else { return }
        self.defaults = defaults
        guard mode == .active else { return }
        let now = Date()
        for key in Array(states.keys) where key.threadId == nil {
            patch(key) { $0.muted = effectiveMute($0, now: now) }
        }
        // First-page buckets don't identify which offscreen chats inherit a default.
        if scan?.enumerated != true || !(scan?.pending.isEmpty ?? false) {
            refresh(replacing: true)
        }
    }

    func setArchive(_ key: ConversationRef, archived: Bool) {
        guard mode == .active, !revoked.contains(key.chatId) else { return }
        touch(key, repair: states[key] == nil)
        patch(key) {
            $0.archived = archived
            if key.threadId != nil { $0.muted = archived }
        }
        scheduleRepair()
    }

    func setNotification(_ response: ChatNotificationSettingResponse) {
        let key = ConversationRef(chatId: response.chatId)
        guard mode == .active, !revoked.contains(key.chatId) else { return }
        touch(key, repair: states[key]?.archived != response.archived)
        patch(key) {
            $0.muteUntil = response.mutedUntil
            $0.muteOverride = response.muteOverride
            $0.muted = response.isMuted
        }
        scheduleExpiry()
        scheduleRepair()
    }

    func clearNotification(_ key: ConversationRef) {
        guard mode == .active, !revoked.contains(key.chatId) else { return }
        touch(key, repair: states[key] == nil)
        patch(key) {
            $0.muteUntil = nil
            $0.muteOverride = nil
            $0.muted = effectiveMute($0, now: Date())
        }
        scheduleExpiry()
        scheduleRepair()
    }

    func membership(_ key: ConversationRef, status: ThreadSubscriptionStatus?) {
        guard mode == .active else { return }
        if let status {
            patch(key) {
                $0.subscribed = status.subscribed
                $0.archived = status.archived
                $0.muted = status.archived
            }
        }
        invalidate(key)
    }

    func message(
        _ message: MessageResponse, appeared: Bool, replay: Bool, memberVisible: Bool, uid: Int32
    ) {
        guard mode == .active, !revoked.contains(message.chatId), message.audioPending != true
        else { return }
        let key = ConversationRef(
            chatId: message.chatId, threadId: message.replyRootId.flatMap(MessageID.init))
        if message.isDeleted {
            delete(key, ids: [message.id])
            return
        }
        guard key.threadId == nil || tracks(key) else { return }
        if key.threadId == nil, message.systemKind?.isMembership == true,
            states[key]?.category != .dm
        {
            // Membership policy is viewer-specific; don't count a visibility-
            // dependent row from the publication alone.
            if memberVisible || states[key] == nil || replay { invalidate(key) }
            return
        }
        if replay {
            invalidate(key)
            return
        }
        guard let state = states[key] else {
            invalidate(key)
            return
        }
        guard Self.after(message.id, state.lastReadMessageId) else { return }
        if !appeared {
            if message.isEdited
                && (state.hasUnreadMention || message.mentions.contains { $0.uid == uid }
                    || message.metadata?.mentionsEveryone == true)
            {
                invalidate(key)
            }
            return
        }
        var journal = activity[key] ?? .init()
        guard !journal.deleted.contains(message.id), journal.arrivals[message.id]?.published != true
        else { return }
        let countable =
            key.threadId == nil || state.subscribed == true
            || state.reactionsReadAt != nil || state.lastReadMessageId != nil
        var arrival = journal.arrivals[message.id] ?? .init()
        arrival.published = true
        arrival.eligible = countable
        if message.sender.uid != uid && isGroup(key) {
            arrival.attention =
                arrival.attention || message.mentions.contains { $0.uid == uid }
                || message.metadata?.mentionsEveryone == true
        }
        // A positive absolute count can already include a delayed publication.
        // Increment only when every existing unread item was counted by us.
        let exact =
            !journal.limited && state.unreadMessageCount < Self.maximum
            && state.unreadMessageCount == Self.counted(journal)
        arrival.counted = countable && exact && !flight.contains(key) && !dirty.contains(key)
        journal.arrivals[message.id] = arrival
        limit(&journal)
        activity[key] = journal
        touch(key, repair: countable && !arrival.counted)
        patch(key) {
            if arrival.counted { $0.count += 1 }
            if arrival.attention { $0.mention = true }
        }
        scheduleRepair()
    }

    func delete(_ key: ConversationRef, ids: Set<MessageID>) {
        guard mode == .active, !revoked.contains(key.chatId), key.threadId == nil || tracks(key)
        else { return }
        var journal = activity[key] ?? .init()
        let state = states[key]
        var changed = false
        var removed: Int64 = 0
        var uncertain = false
        for id in ids where journal.deleted.insert(id).inserted {
            changed = true
            let arrival = journal.arrivals.removeValue(forKey: id)
            if arrival?.counted == true {
                removed += 1
            } else if let state,
                state.lastReadMessageId == id || Self.after(id, state.lastReadMessageId)
            {
                uncertain = true
            }
        }
        guard changed else { return }
        journal.reactions = journal.reactions.filter { !ids.contains($0.key.message) }
        limit(&journal)
        activity[key] = journal
        guard let state else {
            invalidate(key)
            return
        }
        // Never subtract a snapshot-only arrival or infer a count from ID gaps.
        // An absolute cursor or attention flag can change independently on recall.
        let exact =
            !journal.limited && state.unreadMessageCount < Self.maximum
            && state.unreadMessageCount == Self.counted(journal) + removed
        let repair =
            uncertain || state.hasUnreadReaction
            || (removed > 0 && (!exact || state.hasUnreadMention))
        touch(key, repair: repair)
        if exact && removed > 0 {
            patch(key) { $0.count -= removed }
        }
        scheduleRepair()
    }

    func bulkDelete(_ payload: BulkDeletedPayload) {
        guard mode == .active, !revoked.contains(payload.chatId) else { return }
        // Member cleanup emits partial ID batches before the server has repaired
        // cursors. Its completion can carry just the affected roots and no IDs.
        guard payload.complete != false else { return }
        let ids = Set(payload.messageIds)
        func reconcile(_ key: ConversationRef) {
            if ids.isEmpty { invalidate(key) } else { delete(key, ids: ids) }
        }
        reconcile(.init(chatId: payload.chatId))
        for root in payload.threadRootIds ?? [] {
            let key = ConversationRef(chatId: payload.chatId, threadId: root)
            if tracks(key) { reconcile(key) }
        }
    }

    func threadActivity(_ key: ConversationRef, empty: Bool) {
        // ThreadUpdate is sent to subscribers; a previously zero-unread
        // offscreen subscription need not have been in the sparse snapshot.
        if states[key] == nil || empty { invalidate(key) }
    }

    func notification(_ payload: NotificationPayload) {
        let key = ConversationRef(chatId: payload.chatId, threadId: payload.threadRootId)
        guard mode == .active, !revoked.contains(key.chatId) else { return }
        guard let state = states[key] else {
            invalidate(key)
            return
        }
        var journal = activity[key] ?? .init()
        guard !journal.deleted.contains(payload.messageId) else { return }
        if payload.notificationType == .reaction {
            guard let reaction = payload.reaction else {
                invalidate(key)
                return
            }
            guard Self.after(reaction.createdAt, state.reactionsReadAt) else { return }
            let event = Reaction(
                message: payload.messageId, actor: payload.actorUid, at: reaction.createdAt)
            if journal.reactions[event] == false || journal.reactions[event] == reaction.added {
                return
            }
            journal.reactions[event] = reaction.added
            if reaction.added {
                touch(key, repair: false)
                patch(key) { $0.reaction = true }
            } else {
                invalidate(key)
            }
        } else {
            guard Self.after(payload.messageId, state.lastReadMessageId),
                (key.threadId == nil ? state.category : states[.init(chatId: key.chatId)]?.category)
                    != .dm
            else { return }
            journal.arrivals[payload.messageId, default: .init()].attention = true
            touch(key, repair: false)
            patch(key) { $0.mention = true }
        }
        limit(&journal)
        activity[key] = journal
        scheduleRepair()
    }

    /// HTTP and socket use the same per-scope, per-field revision gate.
    @discardableResult
    func personal(_ change: ReadChange) -> Bool {
        guard mode == .active else { return false }
        switch change {
        case .advanced(let key, let response):
            guard acceptMessageRevision(response.personalRevision, at: key) else { return false }
            guard let state = states[key] else {
                invalidate(key)
                return true
            }
            let cursor = response.lastReadMessageId
            if let current = state.lastReadMessageId, !Self.after(cursor, current),
                current != cursor
            {
                invalidate(key)
                return false
            }
            var journal = activity[key] ?? .init()
            let known = Self.counted(journal)
            var through: Int64 = 0
            var later: Int64 = 0
            var laterAttention = false
            for (id, var arrival) in journal.arrivals {
                if Self.after(id, cursor) {
                    if arrival.eligible {
                        later += 1
                        if response.caughtUp {
                            arrival.counted = true
                            journal.arrivals[id] = arrival
                        }
                    }
                    laterAttention = laterAttention || arrival.attention
                } else {
                    if arrival.counted { through += 1 }
                    journal.arrivals.removeValue(forKey: id)
                }
            }
            activity[key] = journal
            let saturated = state.unreadMessageCount >= Self.maximum
            let exact = !saturated && !journal.limited && state.unreadMessageCount == known
            touch(key, repair: saturated || journal.limited || (!response.caughtUp && !exact))
            patch(key) {
                $0.cursor = cursor
                $0.count =
                    response.caughtUp ? later : max(later, $0.count - (saturated ? 0 : through))
                if response.caughtUp || (exact && (key.threadId == nil || state.subscribed == true))
                {
                    $0.mention = laterAttention
                }
            }
        case .markedUnread(let incoming, let revision):
            let key = incoming.conversation
            guard acceptMessageRevision(revision, at: key) else { return false }
            var next = Projection(incoming)
            var journal = activity[key] ?? .init()
            journal.arrivals = journal.arrivals.filter { Self.after($0.key, next.cursor) }
            for id in journal.arrivals.keys { journal.arrivals[id]?.counted = false }
            next.count = max(next.count, Int64(journal.arrivals.values.filter(\.eligible).count))
            next.mention = next.mention || journal.arrivals.values.contains(where: \.attention)
            if let current = states[key] {
                next.archived = current.archived
                next.muted = current.muted
                next.muteUntil = current.mutedUntil
                next.muteOverride = current.muteOverride
                next.subscribed = current.subscribed
                if (revisions[key]?.reaction ?? -1) >= revision {
                    next.reactionsAt = current.reactionsReadAt
                    next.reaction = current.hasUnreadReaction
                }
            }
            if (revisions[key]?.reaction ?? -1) < revision { revisions[key]?.reaction = revision }
            next.reaction = next.reaction || Self.hasReaction(journal, after: next.reactionsAt)
            activity[key] = journal
            touch(key, repair: true)
            replace(next.value, at: key, rewound: true)
            scheduleExpiry()
        case .reactionsRead(let key, let at, let unread, let revision):
            guard !revoked.contains(key.chatId) else { return false }
            var stamp = revisions[key] ?? .init()
            guard stamp.reaction < revision else { return false }
            stamp.reaction = revision
            revisions[key] = stamp
            guard states[key] != nil else {
                invalidate(key)
                return true
            }
            let journal = activity[key] ?? .init()
            touch(key, repair: journal.limited)
            patch(key) {
                $0.reactionsAt = at
                $0.reaction = unread || Self.hasReaction(journal, after: at)
            }
            activity[key]?.reactions = journal.reactions.filter { Self.after($0.key.at, at) }
        }
        scheduleRepair()
        return true
    }

    func hasReceiptRevision(at key: ConversationRef) -> Bool {
        (revisions[key]?.receipt ?? -1) >= 0
    }

    func acceptReceipt(_ revision: Int64, at key: ConversationRef, absolute: Bool = false) -> Bool {
        guard mode == .active, !revoked.contains(key.chatId) else { return false }
        var stamp = revisions[key] ?? .init()
        guard revision > stamp.receipt || (absolute && revision == stamp.receipt) else {
            return false
        }
        stamp.receipt = revision
        revisions[key] = stamp
        return true
    }

    private func acceptMessageRevision(_ revision: Int64, at key: ConversationRef) -> Bool {
        guard !revoked.contains(key.chatId) else { return false }
        var stamp = revisions[key] ?? .init()
        guard revision > stamp.message else { return false }
        stamp.message = revision
        revisions[key] = stamp
        return true
    }

    private func tracks(_ key: ConversationRef) -> Bool {
        watched.contains(key) || states[key] != nil || flight.contains(key)
    }

    private func isGroup(_ key: ConversationRef) -> Bool {
        states[.init(chatId: key.chatId)]?.category == .group
    }

    private static func counted(_ entry: Activity) -> Int64 {
        entry.arrivals.values.reduce(0) { $0 + ($1.counted ? 1 : 0) }
    }

    private static func hasReaction(_ entry: Activity, after date: Date?) -> Bool {
        entry.reactions.contains { $0.value && Self.after($0.key.at, date) }
    }

    private static func after<T: Comparable>(_ value: T?, _ boundary: T?) -> Bool {
        guard let value else { return false }
        return boundary.map { value > $0 } ?? true
    }

    private func limit(_ ledger: inout Activity) {
        if ledger.arrivals.count > Int(Self.maximum), let oldest = ledger.arrivals.keys.min() {
            ledger.arrivals.removeValue(forKey: oldest)
            ledger.limited = true
        }
        if ledger.reactions.count > Int(Self.maximum),
            let oldest = ledger.reactions.min(by: { $0.key.at < $1.key.at })
        {
            ledger.reactions.removeValue(forKey: oldest.key)
            ledger.limited = true
        }
        if ledger.deleted.count > Int(Self.maximum) {
            ledger.deleted = Set(ledger.deleted.sorted(by: >).prefix(Int(Self.maximum)))
            ledger.limited = true
        }
    }

    private func effectiveMute(_ state: Projection, now: Date) -> Bool {
        if let until = state.muteUntil, until > now { return true }
        if let override = state.muteOverride { return override }
        return defaults?.mutedByDefault(kind: state.category == .dm ? .dm : .group) ?? false
    }

    private func scheduleExpiry() {
        let now = Date()
        let next = states.values.lazy.compactMap(\.mutedUntil)
            .filter { $0 > now && $0 < Self.distantMute }.min()
        scheduleExpiry(at: next)
    }

    private func scheduleExpiry(at next: Date?) {
        guard expiry != next else { return }
        expiry = next
        expiryTask?.cancel()
        expiryTask = nil
        guard let next else { return }
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(min(next.timeIntervalSinceNow, 86_400))) } catch
            { return }
            guard let self, !Task.isCancelled else { return }
            expiry = nil
            let now = Date()
            for key in Array(states.keys) {
                guard let state = states[key], let until = state.mutedUntil,
                    until <= now, state.muted
                else { continue }
                if defaults == nil, state.muteOverride == nil {
                    invalidate(key)
                } else {
                    touch(key, repair: false)
                    patch(key) { $0.muted = self.effectiveMute($0, now: now) }
                }
            }
            scheduleExpiry()
            scheduleRepair()
        }
    }

    private func scheduleBadges() {
        badgesDirty = true
        schedulePublication()
    }

    private func schedulePublication() {
        guard publicationTask == nil else { return }
        let request = epoch
        publicationTask = Task { [weak self] in
            await Task.yield()
            guard let self, request == epoch, !Task.isCancelled else { return }
            publicationTask = nil
            flush()
        }
    }

    /// Install accepted cursors before choosing an offline replay target.
    func flush() {
        if !changes.isEmpty {
            let updates = Array(changes.values)
            changes.removeAll(keepingCapacity: true)
            publishStates(updates)
        }
        guard badgesDirty else { return }
        badgesDirty = false
        let ready = scan?.enumerated == true && scan?.pending.isEmpty == true
        var back: MainUnreadSnapshot?
        let showMessages = settings?.showUnreadMessageCount ?? false
        if ready {
            if summaryDirty || summary == nil {
                summary = Self.collections(states.values)
                summaryDirty = false
            }
            let chats = states.values.compactMap { value -> MainUnreadSnapshot.Chat? in
                guard value.category != .thread, !value.archived, !value.muted,
                    value.unreadMessageCount > 0
                else { return nil }
                return .init(
                    chatId: value.conversation.chatId, unreadCount: value.unreadMessageCount)
            }.sorted { $0.chatId < $1.chatId }
            back = .init(showUnreadMessageCount: showMessages, chats: chats)
        }
        let collections = ready || !invalidatedSummary ? summary : nil
        publishBadges(Self.badges(collections, showMessages: showMessages, back: back))
    }

    private static func contributes(_ state: UnreadState) -> Bool {
        (state.category != .thread || state.subscribed == true)
            && (state.unreadMessageCount > 0 || state.hasUnreadMention || state.hasUnreadReaction)
    }

    private struct Bucket: Hashable {
        let category: UnreadCategory
        let archived: Bool
        let muted: Bool
    }

    private struct Counts {
        var messages: Int64 = 0
        var conversations: Int64 = 0
        var badge: Int64 = 0
        var mention = false
        var reaction = false
    }

    private static func collections(_ entries: Dictionary<ConversationRef, UnreadState>.Values)
        -> [UnreadCollection]
    {
        var totals: [Bucket: Counts] = [:]
        for value in entries where contributes(value) {
            let key = Bucket(category: value.category, archived: value.archived, muted: value.muted)
            var bucket = totals[key] ?? .init()
            bucket.messages = min(maximum, bucket.messages + value.unreadMessageCount)
            if value.unreadMessageCount > 0 { bucket.conversations += 1 }
            if !value.archived
                && ((!value.muted && value.unreadMessageCount > 0)
                    || value.hasUnreadMention || value.hasUnreadReaction)
            {
                bucket.badge += 1
            }
            bucket.mention = bucket.mention || value.hasUnreadMention
            bucket.reaction = bucket.reaction || value.hasUnreadReaction
            totals[key] = bucket
        }
        return totals.map { key, value in
            .init(
                category: key.category, archived: key.archived, muted: key.muted,
                unreadMessageCount: value.messages, unreadConversationCount: value.conversations,
                badgeConversationCount: value.badge, hasUnreadMention: value.mention,
                hasUnreadReaction: value.reaction)
        }
    }

    private static func badges(
        _ collections: [UnreadCollection]?, showMessages: Bool, back: MainUnreadSnapshot?
    ) -> Badges {
        guard let collections else { return .init(summaries: [], icon: nil, back: nil) }
        let icon = collections.reduce(Int64(0)) { result, bucket in
            guard !bucket.archived, bucket.category != .thread else { return result }
            return result
                + (showMessages
                    ? (bucket.muted ? 0 : bucket.unreadMessageCount)
                    : bucket.badgeConversationCount)
        }
        let summaries = ConversationTabBadges.unreadViews.map { view in
            let categories = view.selector.categories ?? []
            var messages: Int64 = 0
            var conversations: Int64 = 0
            var unmutedMessages: Int64 = 0
            var unmutedConversations: Int64 = 0
            var mention = false
            var unmutedMention = false
            for bucket in collections where bucket.archived == view.selector.archived {
                let included: Bool
                switch bucket.category {
                case .group: included = categories.contains(.group)
                case .dm: included = categories.contains(.dm)
                case .thread:
                    included = categories.contains(.groupThread) || categories.contains(.dmThread)
                }
                guard included else { continue }
                messages += bucket.unreadMessageCount
                conversations += bucket.unreadConversationCount
                mention = mention || bucket.hasUnreadMention
                if !bucket.muted {
                    unmutedMessages += bucket.unreadMessageCount
                    unmutedConversations += bucket.unreadConversationCount
                    unmutedMention = unmutedMention || bucket.hasUnreadMention
                }
            }
            return ConversationUnreadSummary(
                key: view.key, unreadAttentionCount: mention ? 1 : 0,
                unreadConversationCount: conversations, unreadMessageCount: min(maximum, messages),
                unreadUnmutedAttentionCount: unmutedMention ? 1 : 0,
                unreadUnmutedConversationCount: unmutedConversations,
                unreadUnmutedMessageCount: min(maximum, unmutedMessages))
        }
        return .init(
            summaries: summaries, icon: showMessages ? min(maximum, icon) : icon, back: back)
    }

    private struct Projection {
        let key: ConversationRef
        let category: UnreadCategory
        var archived: Bool
        var muted: Bool
        var muteUntil: Date?
        var muteOverride: Bool?
        var subscribed: Bool?
        var cursor: MessageID?
        var reactionsAt: Date?
        var count: Int64
        var mention: Bool
        var reaction: Bool

        init(_ state: UnreadState) {
            key = state.conversation
            category = state.category
            archived = state.archived
            muted = state.muted
            muteUntil = state.mutedUntil
            muteOverride = state.muteOverride
            subscribed = state.subscribed
            cursor = state.lastReadMessageId
            reactionsAt = state.reactionsReadAt
            count = state.unreadMessageCount
            mention = state.hasUnreadMention
            reaction = state.hasUnreadReaction
        }

        var value: UnreadState {
            .init(
                conversation: key, category: category, archived: archived, muted: muted,
                mutedUntil: muteUntil, muteOverride: muteOverride, subscribed: subscribed,
                lastReadMessageId: cursor, reactionsReadAt: reactionsAt,
                unreadMessageCount: min(AccountUnreadStore.maximum, count),
                hasUnreadMention: mention, hasUnreadReaction: reaction)
        }
    }
}
