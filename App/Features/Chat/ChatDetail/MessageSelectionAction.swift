import ChahuaAPI
import SwiftUI

/// Selection owns cancellation; the shell only places its current close control.
struct MessageSelectionAction: Equatable {
    let conversation: ConversationKey
    let count: Int
    let perform: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.conversation == rhs.conversation && lhs.count == rhs.count
    }
}

struct MessageSelectionActionKey: PreferenceKey {
    static let defaultValue: MessageSelectionAction? = nil

    static func reduce(
        value: inout MessageSelectionAction?, nextValue: () -> MessageSelectionAction?
    ) {
        if let next = nextValue() { value = next }
    }
}
