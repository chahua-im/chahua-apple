import ChahuaAPI
import SwiftUI

struct ProfileAttachmentBrowser: View {
    @ObservedObject var store: ChatStore
    let currentUserID: Int32
    let chatID: String
    let kind: ChatAttachmentKind
    @State private var locating: MessageResponse?
    @State private var target: Source?
    @State private var failed = false

    private struct Source: Hashable {
        let chat: ChatListItem
        let message: MessageResponse
    }

    var body: some View {
        ChatAttachmentsView(store: store, chatID: chatID, kind: kind) { message in
            locating = message
        }
        .disabled(locating != nil)
        .overlay { if locating != nil { ProgressView() } }
        .task(id: locating?.id) {
            guard let locating else { return }
            defer { self.locating = nil }
            do {
                // A relationship can expose an older DM outside the loaded chat list.
                let chat: ChatListItem
                if let known = store.chat(id: chatID) {
                    chat = known
                } else {
                    chat = try await store.socialChat(id: chatID)
                }
                try Task.checkCancellation()
                target = Source(chat: chat, message: locating)
            } catch is CancellationError {
            } catch { failed = true }
        }
        .alert("Couldn’t open source message", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        }
        .navigationDestination(item: $target) { source in
            ChatDetailPresentation(
                chat: source.chat, currentUserID: currentUserID, store: store,
                threadID: source.message.replyRootId, initialPosition: .message(source.message.id)
            )
            .environment(\.chatHeaderInset, 0)
            .environment(\.pushSplitDetail, nil)
        }
        // Profile cards can sit above the authenticated scene's media presenter.
        .modifier(ImageDetailPresentation(messages: store.conversationMessages))
    }
}
