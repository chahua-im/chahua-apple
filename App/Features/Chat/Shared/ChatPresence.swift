import ChahuaAPI
import Combine
import Foundation

/// The mounted UI consumers share one replaceable socket watch. Keep its wire
/// scope deterministic and within the server's 100-user / 4-group limits.
struct PresenceScope: Equatable {
    var userIDs: [Int32] = []
    var chatIDs: [String] = []

    var isEmpty: Bool { userIDs.isEmpty && chatIDs.isEmpty }

    static func combined(_ scopes: some Sequence<PresenceScope>) -> PresenceScope {
        var users = Set<Int32>()
        var groups = Set<String>()
        for scope in scopes {
            users.formUnion(scope.userIDs)
            groups.formUnion(scope.chatIDs)
        }
        return PresenceScope(
            userIDs: Array(users.sorted().prefix(100)),
            chatIDs: Array(groups.sorted().prefix(4)))
    }
}

struct ChatPresenceSnapshot: Equatable {
    var userPresence: [Int32: UserPresenceResponse] = [:]
    var groupPresence: [String: GroupPresenceResponse] = [:]
}

/// Presence watches change as rows enter and leave the viewport. Publish their
/// results to status views, not to the shell and every hosted list row.
@MainActor
final class ChatPresenceStore: ObservableObject {
    @Published private(set) var snapshot = ChatPresenceSnapshot()

    func replace(with next: ChatPresenceSnapshot) {
        guard snapshot != next else { return }
        ScrollPerformanceTrace.event("Presence.SnapshotChanged")
        snapshot = next
    }
}
