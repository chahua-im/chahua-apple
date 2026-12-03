import ChahuaAPI
import SwiftUI

/// A real outgoing timeline bubble, without conversation or composer actions.
struct ForwardMessagePreview: View {
    @ObservedObject private var store: ChatStore
    let message: MessageResponse
    let records: [MessageResponse]
    let width: CGFloat
    @State private var showsRecords = false

    init(store: ChatStore, message: MessageResponse, records: [MessageResponse], width: CGFloat) {
        self.store = store
        self.message = message
        self.records = records
        self.width = width
    }

    var body: some View {
        ForwardReadOnlyRow(
            row: .message(
                .init(
                    entry: .remote(message), isOutgoing: true, groupPosition: .single,
                    showsSenderName: false)),
            width: width, currentUserID: store.currentUserProfile?.uid ?? message.sender.uid,
            showsMessageDetails: false,
            openForwardedMessages: canOpenRecords ? { _ in showsRecords = true } : nil
        )
        .frame(maxWidth: .infinity)
        .sheet(isPresented: $showsRecords) {
            NavigationStack {
                ForwardPreviewRecordsView(
                    store: store, localRecords: records.isEmpty ? nil : records,
                    location: records.isEmpty
                        ? .init(chatID: message.chatId, messageID: message.id) : nil,
                    close: { showsRecords = false })
            }
            .frame(minWidth: 320, idealWidth: 720, minHeight: 400, idealHeight: 720)
        }
    }

    private var canOpenRecords: Bool {
        message.messageType == .forwarded && !message.isDeleted
            && (!records.isEmpty || message.forwardedBundleId != nil)
    }
}

private struct ForwardBundleLocation: Hashable, Identifiable {
    let chatID: String
    let messageID: MessageID
    var bundleID: String?
    var id: Self { self }
}

/// Local selection records are shown immediately. Existing child bundles retain
/// their original wrapper as authority, never using a bare bundle ID or navigating
/// the active conversation. All quote callbacks remain absent at every depth.
private struct ForwardPreviewRecordsView: View {
    @ObservedObject var store: ChatStore
    let localRecords: [MessageResponse]?
    let location: ForwardBundleLocation?
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var loadedRecords: [MessageResponse]?
    @State private var redactedReplyIDs: Set<MessageID> = []
    @State private var failed = false
    @State private var unavailable = false
    @State private var retryID = 0
    @State private var child: ForwardBundleLocation?

    private var records: [MessageResponse]? { localRecords ?? loadedRecords }

    var body: some View {
        content
            .background(ChahuaTheme.conversationBackground(for: colorScheme))
            .navigationTitle("Forwarded Messages")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: close)
                }
            }
            .navigationDestination(item: $child) { location in
                ForwardPreviewRecordsView(
                    store: store, localRecords: nil, location: location, close: close)
            }
            .task(id: retryID) {
                if localRecords == nil { await load() }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let records {
            if records.isEmpty {
                Text("No messages yet")
                    .foregroundStyle(ChahuaTheme.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ForwardReadOnlyTimeline(
                    messages: records, currentUserID: store.currentUserProfile?.uid ?? 0,
                    redactedReplyIDs: redactedReplyIDs.union(
                        records.compactMap { $0.replyToMessage?.isDeleted == true ? $0.id : nil }),
                    openForwardedMessages: openBundle)
            }
        } else if failed {
            ForwardHistoryFailureView(
                title: unavailable
                    ? "Forwarded messages unavailable" : "Couldn’t load forwarded messages",
                unavailable: unavailable, retry: { retryID += 1 })
        } else {
            ProgressView("Loading forwarded messages…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func openBundle(_ message: MessageResponse) {
        guard message.messageType == .forwarded, !message.isDeleted,
            let bundleID = message.forwardedBundleId
        else { return }
        if let location {
            child = .init(
                chatID: location.chatID, messageID: location.messageID, bundleID: bundleID)
        } else {
            child = .init(chatID: message.chatId, messageID: message.id)
        }
    }

    private func load() async {
        guard let location else { return }
        failed = false
        unavailable = false
        do {
            let response = try await store.forwardedMessages(
                chatID: location.chatID, messageID: location.messageID, bundleID: location.bundleID)
            try Task.checkCancellation()
            redactedReplyIDs = Set(
                response.messages.compactMap { record in
                    if case .redacted? = record.reply { return record.originalMessageId }
                    return nil
                })
            loadedRecords = response.messages.map(\.timelineMessage)
        } catch {
            guard !Task.isCancelled else { return }
            unavailable = ForwardHistoryFailureView.isUnavailable(error)
            failed = true
        }
    }
}
