import Combine
import CryptoKit
import Foundation

@MainActor
final class GlobalSearchHistoryStore {
    static let limit = 20

    struct Account {
        fileprivate let store: GlobalSearchHistoryStore
        fileprivate let uid: Int32

        var queries: [String] { store.defaults.stringArray(forKey: store.key(for: uid)) ?? [] }

        var updates: AnyPublisher<[String], Never> {
            store.changes.compactMap { change in change.uid == uid ? change.queries : nil }
                .eraseToAnyPublisher()
        }

        func replace(with queries: [String]) {
            let key = store.key(for: uid)
            if queries.isEmpty {
                store.defaults.removeObject(forKey: key)
            } else {
                store.defaults.set(queries, forKey: key)
            }
            store.changes.send((uid, queries))
        }
    }

    private let defaults: UserDefaults
    private let namespaceHash: String
    private let changes = PassthroughSubject<(uid: Int32, queries: [String]), Never>()

    init(defaults: UserDefaults, namespace: String) {
        self.defaults = defaults
        namespaceHash = SHA256.hash(data: Data(namespace.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    func account(_ uid: Int32) -> Account { Account(store: self, uid: uid) }

    private func key(for uid: Int32) -> String { "chat.search.recents.v1.\(namespaceHash).\(uid)" }
}
