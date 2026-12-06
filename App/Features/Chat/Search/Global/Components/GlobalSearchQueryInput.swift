import SwiftUI

// SwiftUI TextField cannot intercept software Backspace at the start of the query
// or hide its caret while a separate token is selected. Keep native text editing
// (including marked text) and handle only the commands that cross that boundary.
struct GlobalSearchQueryInput: View {
    enum Command { case backspace, deleteForward, left, right, up, down, tab, escape }

    @Binding var text: String
    @Binding var isFocused: Bool
    let selection: GlobalSearchQuerySelection
    let hidesPrompt: Bool
    let hidesCaret: Bool
    let onSubmit: () -> Void
    let onActivity: () -> Void
    let onCommand: (Command, Bool) -> Bool

    var prompt: String { AppLanguage.localized("Search chats, people and messages") }

    var body: some View {
        #if os(macOS)
            GlobalSearchQueryInputAppKit(input: self)
        #else
            GlobalSearchQueryInputUIKit(input: self)
        #endif
    }
}
