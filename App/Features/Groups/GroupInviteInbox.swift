import ChahuaAPI
import Combine
import CryptoKit
import Foundation

/// Managed IDs are a per-account hint to check the server, never proof of authority.
/// Pending counts and applicant details stay in memory only.
@MainActor
final class JoinRequestInbox: ObservableObject {
    @Published private(set) var chats: [PendingInviteChat] = []
    @Published private(set) var failed = false
    let changed = PassthroughSubject<String, Never>()
    let accessLost = PassthroughSubject<String, Never>()
    private var managed = Set<String>()
    private var removedDuringLoad = Set<String>()
    private var account: Int32?
    private var connected = false
    private var loading = false
    private var queued = false
    private var task: Task<Void, Never>?
    private let defaults: UserDefaults?
    private let namespace: String
    private let fetch: () async throws -> [PendingInviteChat]

    init(
        defaults: UserDefaults? = nil, namespace: String = "",
        fetch: @escaping () async throws -> [PendingInviteChat]
    ) {
        self.defaults = defaults
        self.namespace = SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }
            .joined()
        self.fetch = fetch
    }

    deinit { task?.cancel() }

    private func key(_ uid: Int32) -> String { "chat.managed.groups.v1.\(namespace).\(uid)" }

    func setAccount(_ uid: Int32?) {
        guard account != uid else { return }
        cancel()
        account = uid
        chats = []
        failed = false
        managed = Set(uid.flatMap { defaults?.stringArray(forKey: key($0)) } ?? [])
        refresh()
    }

    func setConnected(_ value: Bool) {
        connected = value
        if value { refresh() } else { cancel() }
    }

    func mayManage(_ chatID: String) -> Bool { managed.contains(chatID) }

    func count(for chatID: String) -> Int { chats.first { $0.id == chatID }?.count ?? 0 }

    func acceptRole(_ role: GroupRole, chatID: String, fromEvent: Bool = false) {
        if role == .member {
            remove(chatID)
        } else if account != nil {
            let inserted = managed.insert(chatID).inserted
            if inserted { save() }
            if fromEvent || (inserted && managed.count == 1) { refresh() }
        }
    }

    func requestsChanged(_ chatID: String) {
        guard account != nil else { return }
        if managed.insert(chatID).inserted { save() }
        changed.send(chatID)
        if task == nil || loading { schedule(delay: .seconds(3)) }
    }

    func remove(_ chatID: String) {
        if loading { removedDuringLoad.insert(chatID) }
        guard managed.remove(chatID) != nil else { return }
        save()
        chats.removeAll { $0.id == chatID }
        accessLost.send(chatID)
        if managed.isEmpty {
            cancel()
            failed = false
        }
    }

    private func save() {
        guard let account, let defaults else { return }
        if managed.isEmpty {
            defaults.removeObject(forKey: key(account))
        } else {
            defaults.set(Array(managed), forKey: key(account))
        }
    }

    private func cancel() {
        task?.cancel()
        task = nil
        loading = false
        queued = false
        removedDuringLoad.removeAll()
    }

    func refresh() { schedule(delay: .zero) }

    private func schedule(delay: Duration) {
        guard account != nil, connected, !managed.isEmpty else { return }
        if loading {
            queued = true
            return
        }
        task?.cancel()
        task = Task { [weak self] in
            if delay != .zero { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled else { return }
            loading = true
            removedDuringLoad.removeAll()
            do {
                let response = try await fetch()
                guard !Task.isCancelled else { return }
                chats = response.filter { !removedDuringLoad.contains($0.id) }
                let previousCount = managed.count
                managed.formUnion(chats.lazy.map(\.id))
                if managed.count != previousCount { save() }
                failed = false
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            task = nil
            loading = false
            if queued {
                queued = false
                refresh()
            }
        }
    }
}
