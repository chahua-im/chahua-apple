import ChahuaAPI
import Combine
import Foundation

enum ThreadHeat: Int {
    case normal, warm, hot
}

extension ThreadActivity {
    func heat(at now: Date) -> ThreadHeat {
        guard activeUntil > now else { return .normal }
        if let hotUntil, hotUntil > now { return .hot }
        if let warmUntil, warmUntil > now { return .warm }
        return .normal
    }

    func nextChange(after now: Date) -> Date {
        switch heat(at: now) {
        case .hot: min(hotUntil!, activeUntil)
        case .warm: min(warmUntil!, activeUntil)
        case .normal: activeUntil
        }
    }
}

/// One connection watches one group. This projection is independent of personal
/// thread subscriptions and of which root rows happen to be loaded on screen.
@MainActor
final class ThreadDiscovery: ObservableObject {
    @Published private(set) var chatID: String?
    @Published private(set) var items: [ActiveThread] = []
    @Published private(set) var failed = false
    @Published private(set) var retrying = false
    private var serverOffset: TimeInterval = 0
    private var checkpoint: String?
    private var socket: (any RealtimeConnection)?
    private var socketWatch: String?
    private var pending: UInt64?
    private var serial: UInt64 = 0
    private var sendTask: Task<Void, Never>?
    private var connectionRevision = 0
    private var expiryTask: Task<Void, Never>?

    var serverNow: Date { Date().addingTimeInterval(serverOffset) }

    func watch(_ id: String?) {
        guard id != chatID else { return }
        clear()
        chatID = id
        reconcileWatch()
    }

    func disconnect() {
        connectionRevision &+= 1
        socket = nil
        socketWatch = nil
        pending = nil
        if retrying { retrying = false }
        sendTask?.cancel()
        sendTask = nil
    }

    /// Called while building the final resume frame. Do not carry an in-memory
    /// projection across a cache replacement or a failed checkpoint commit.
    func prepareResume(cursors: [String: String]) -> String? {
        guard let chatID, let checkpoint, cursors[chatID] == checkpoint else {
            clear()
            return nil
        }
        socketWatch = chatID
        return chatID
    }

    func resumed(on socket: any RealtimeConnection) {
        self.socket = socket
        reconcileWatch()
    }

    func invalidate(_ id: String) {
        guard id == chatID else { return }
        // An aligned snapshot may itself emit a reset immediately before its
        // result. Retain that request, but never its old baseline.
        let request = pending
        clear()
        pending = request
        reconcileWatch()
    }

    private func clear() {
        pending = nil
        if retrying { retrying = false }
        checkpoint = nil
        expiryTask?.cancel()
        expiryTask = nil
        if failed { failed = false }
        if !items.isEmpty { items = [] }
    }

    func reconcileWatch() {
        guard let socket, pending == nil else { return }
        let stop = chatID == nil
        guard let id = chatID ?? socketWatch, stop || socketWatch != id || checkpoint == nil else {
            return
        }
        serial &+= 1
        let request = serial
        socketWatch = chatID
        pending = stop ? nil : request
        if failed { retrying = true }
        let previous = sendTask
        let revision = connectionRevision
        sendTask = Task { [weak self] in
            // Preserve order even if the user switches A → B → none before
            // the first send finishes: stopping B alone would leave A watched.
            await previous?.value
            guard !Task.isCancelled, self?.connectionRevision == revision else { return }
            do {
                try await socket.sendThreadDiscoverySnapshot(
                    requestID: request, chatID: id, stop: stop)
            } catch {
                guard let self, pending == request else { return }
                pending = nil
                if retrying { retrying = false }
                failed = true
            }
        }
    }

    func receive(_ snapshot: ThreadDiscoverySnapshot, cursor: String?) {
        guard snapshot.requestID == pending, snapshot.chatID == chatID else { return }
        pending = nil
        guard let at = snapshot.at, at == cursor else {
            clear()
            failed = true
            return
        }
        if retrying { retrying = false }
        if failed { failed = false }
        checkpoint = at
        serverOffset = snapshot.serverNow.timeIntervalSinceNow
        update(snapshot.items)
    }

    func apply(_ batch: MessageSyncBatch) {
        guard batch.chatID == chatID, checkpoint == batch.from else { return }
        checkpoint = batch.to
        var next: [MessageID: ActiveThread]?
        for change in batch.changes {
            let id: MessageID
            let item: ActiveThread?
            switch change {
            case .upsert(let root, _):
                guard root.replyRootId == nil else { continue }
                id = root.id
                if let info = root.threadInfo, let activity = info.activity {
                    item = ActiveThread(
                        threadRootId: id, rootPreview: root.isDeleted ? nil : root.replyPreview,
                        replyCount: info.replyCount, activity: activity)
                } else {
                    item = nil
                }
            case .delete(let deleted, let parent):
                guard parent == nil else { continue }
                id = deleted
                item = nil
            }
            if next == nil {
                guard item != nil || items.contains(where: { $0.id == id }) else { continue }
                next = Dictionary(uniqueKeysWithValues: items.lazy.map { ($0.id, $0) })
            }
            next?[id] = item
        }
        if let next { update(next.values) }
    }

    private func update(_ candidates: some Sequence<ActiveThread>) {
        expiryTask?.cancel()
        let now = serverNow
        items = candidates.filter { $0.activity.activeUntil > now }.sorted {
            let a = $0.activity.lastReplyAt
            let b = $1.activity.lastReplyAt
            return a == b ? $0.id < $1.id : a > b
        }
        guard let next = items.lazy.map({ $0.activity.nextChange(after: now) }).min() else {
            return
        }
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSince(now)))) } catch {
                return
            }
            guard let self else { return }
            update(items)
        }
    }
}
