import ChahuaAPI
import SwiftUI

/// A destination snapshot, not a second active conversation. The read bridge does
/// not accept history into the live store and no read/draft/navigation hooks exist.
struct ForwardRecentMessagesView: View {
    @ObservedObject private var store: ChatStore
    let destination: ConversationListItem
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var messages: [MessageResponse]?
    @State private var failed = false
    @State private var unavailable = false
    @State private var retryID = 0

    init(store: ChatStore, destination: ConversationListItem) {
        self.store = store
        self.destination = destination
    }

    var body: some View {
        NavigationStack {
            content
                .background(ChahuaTheme.conversationBackground(for: colorScheme))
                .navigationTitle("Recent messages")
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 2) {
                            Text("Recent messages").font(.headline)
                            Text(verbatim: destination.title)
                                .font(.caption)
                                .foregroundStyle(ChahuaTheme.secondaryText)
                                .lineLimit(1)
                        }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
                .task(id: retryID) { await load() }
        }
        .frame(minWidth: 320, idealWidth: 720, minHeight: 400, idealHeight: 720)
    }

    @ViewBuilder
    private var content: some View {
        if let messages {
            if messages.isEmpty {
                Text("No messages yet")
                    .foregroundStyle(ChahuaTheme.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ForwardReadOnlyTimeline(
                    messages: messages, currentUserID: store.currentUserProfile?.uid ?? 0,
                    isThreadTimeline: destination.id.threadID != nil, alignsToBottom: true)
            }
        } else if failed {
            ForwardHistoryFailureView(
                title: unavailable ? "Messages unavailable" : "Couldn’t load messages",
                unavailable: unavailable, retry: { retryID += 1 })
        } else {
            ProgressView("Loading messages")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func load() async {
        failed = false
        unavailable = false
        do {
            let loaded = try await store.forwardRecentMessages(destination: destination)
            try Task.checkCancellation()
            messages = loaded
        } catch {
            guard !Task.isCancelled else { return }
            unavailable = ForwardHistoryFailureView.isUnavailable(error)
            failed = true
        }
    }
}
