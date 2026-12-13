import ChahuaAPI
import SwiftUI

/// Destinations that belong to the split pane rather than an independent sheet or phone stack.
enum SplitDetailDestination: Hashable {
    case records(Records)
    case message(ChatListItem, MessageResponse)
    case conversation(ChatListItem)

    struct Records: Hashable {
        let session: ForwardedRecordsSession
        var bundleID: String? = nil

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.session === rhs.session && lhs.bundleID == rhs.bundleID
        }

        nonisolated func hash(into hasher: inout Hasher) {
            hasher.combine(ObjectIdentifier(session))
            hasher.combine(bundleID)
        }
    }
}

typealias PushSplitDetail = @MainActor @Sendable (SplitDetailDestination) -> Void

private struct PushSplitDetailKey: EnvironmentKey {
    static let defaultValue: PushSplitDetail? = nil
}

extension EnvironmentValues {
    var pushSplitDetail: PushSplitDetail? {
        get { self[PushSplitDetailKey.self] }
        set { self[PushSplitDetailKey.self] = newValue }
    }
}

/// Keep the selection and its stack in one state update. The timeline's
/// anchor still belongs to the shell and survives a return to the same root.
struct ConversationDetailNavigation {
    enum GroupRoute: Hashable {
        case info(ChatListItem)
        case search(ChatListItem)
        case source(ChatListItem, MessageResponse)
        case thread(ChatListItem, MessageResponse)
    }

    enum Route: Hashable {
        case thread(ConversationKey)
        case group(GroupRoute)
        case destination(SplitDetailDestination)
    }

    var conversation: ConversationKey?
    var path: [Route] = []

    mutating func select(_ next: ConversationKey?) -> Bool {
        let returnsToTimeline = next == conversation && !path.isEmpty
        path.removeAll()
        conversation = next
        return returnsToTimeline
    }

    func canPush(from source: Route?, in conversation: ConversationKey?) -> Bool {
        self.conversation == conversation && path.last == source
    }
}
