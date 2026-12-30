import ChahuaAPI
import SwiftUI

struct ThreadInfoView: View {
    @ObservedObject var store: ChatStore
    let chat: ChatListItem
    let threadID: String
    @ObservedObject var timeline: ConversationTimelineModel
    let onOpenMessage: (MessageResponse) -> Void
    let canManagePins: () -> Bool

    var body: some View {
        let scope = ThreadInfoScope(
            storeID: ObjectIdentifier(store), accountUID: store.currentUserProfile?.uid,
            chatID: chat.id, threadID: threadID)
        ThreadInfoContent(
            store: store, chat: chat, threadID: threadID, timeline: timeline,
            onOpenMessage: onOpenMessage, canManagePins: canManagePins, scope: scope
        )
        .id(scope)
    }
}

private struct ThreadInfoScope: Hashable {
    let storeID: ObjectIdentifier
    let accountUID: Int32?
    let chatID: String
    let threadID: String
}

/// Participant pages are authoritative; cached messages are used only for the root preview.
private struct ThreadInfoContent: View {
    @Environment(\.conversationDisplayValues) private var display
    @ObservedObject var store: ChatStore
    let chat: ChatListItem
    let threadID: String
    @ObservedObject var timeline: ConversationTimelineModel
    let onOpenMessage: (MessageResponse) -> Void
    let canManagePins: () -> Bool
    let scope: ThreadInfoScope
    @Environment(\.openUserProfile) private var openUserProfile
    @State private var fetchedRoot: MessageResponse?
    @State private var rootFailed = false
    @State private var rootRequest = 0
    @State private var participants: [User] = []
    @State private var participantCursor: Int32?
    @State private var participantsLoaded = false
    @State private var participantLoadID: UUID?
    @State private var participantFailure: String?
    @State private var participantRequest = 0
    @State private var showsPinnedMessages = false
    @State private var selectedPin: MessageResponse?
    @State private var selectedProfile: UserProfileRoute?
    @State private var threadMessageTarget: MessageResponse?

    private var isCurrentAccount: Bool {
        ObjectIdentifier(store) == scope.storeID
            && store.currentUserProfile?.uid == scope.accountUID
    }

    private var cached: ThreadListItem? {
        let matches: (ThreadListItem) -> Bool = {
            $0.chatId == chat.id && $0.threadRootMessage.id.description == threadID
        }
        return store.state.threads.first(where: matches)
            ?? store.state.archivedThreads.first(where: matches)
    }

    private var root: MessageResponse? {
        MessageID(threadID).flatMap { timeline.originalMessage($0) } ?? fetchedRoot
    }

    var body: some View {
        List {
            Section("Thread") {
                if let preview = root?.replyPreview ?? cached?.threadRootMessage {
                    if chat.kind == .group, display.hidesGroupPreview(preview) {
                        Text("[Blocked message]")
                    } else {
                        MessageSummaryText(preview, color: .primary, lineLimit: 4)
                    }
                } else if rootFailed {
                    Button("Couldn’t load thread root. Retry") { rootRequest += 1 }
                } else {
                    ProgressView("Loading thread…")
                }
                if let count = cached?.replyCount ?? root?.threadInfo?.replyCount {
                    LabeledContent("Replies") { Text(count, format: .number) }
                    if count > 0,
                        let date = cached?.lastReplyAt ?? root?.threadInfo?.activity?.lastReplyAt
                            ?? root?.threadInfo?.lastReply?.createdAt
                    {
                        LabeledContent("Latest reply") {
                            Text(date, format: .dateTime.year().month().day().hour().minute())
                        }
                    }
                }
                if let root {
                    Button("Show original in chat", systemImage: "arrow.up.left") {
                        onOpenMessage(root)
                    }
                } else if rootFailed && cached != nil {
                    Button("Couldn’t load thread root. Retry") { rootRequest += 1 }
                }
            }
            Section {
                ThreadNotificationControl(store: store, chatID: chat.id, threadID: threadID)
                Button("Pinned Messages", systemImage: "pin") { showsPinnedMessages = true }
            }
            Section {
                NavigationLink {
                    participantList
                } label: {
                    Label("Participants", systemImage: "person.2")
                }
            }
            Section("Thread attachments") {
                attachmentLink("Images", kind: .image)
                attachmentLink("Videos", kind: .video)
                attachmentLink("Files", kind: .other)
            }
        }
        .navigationTitle("Thread Info")
        .task(id: rootRequest) { await loadRoot() }
        .sheet(
            isPresented: $showsPinnedMessages,
            onDismiss: {
                // Finish dismissing the list before pushing its selected message.
                threadMessageTarget = selectedPin
                selectedPin = nil
                if let selectedProfile {
                    self.selectedProfile = nil
                    openUserProfile(selectedProfile)
                }
            }
        ) {
            ChatPinnedMessagesSheet(
                scope: .init(chatID: chat.id, threadID: threadID),
                controller: store.pins, canManage: { isCurrentAccount && canManagePins() },
                onSelect: {
                    selectedPin = $0
                    showsPinnedMessages = false
                }, onProfile: { selectedProfile = profileRoute($0) }, showsVoiceHeader: true
            )
            .voicePlaybackCover { showsPinnedMessages = false }
        }
        .navigationDestination(item: $threadMessageTarget) { message in
            // The root has no replyRootId, but a thread pin still jumps inside
            // this thread rather than returning to the parent-chat timeline.
            ChatDetailPresentation(
                chat: chat, currentUserID: timeline.currentUserID, store: store,
                threadID: threadID, initialPosition: .message(message.id))
        }
    }

    private func profileRoute(_ uid: Int32) -> UserProfileRoute {
        .init(uid: uid, groupID: chat.kind == .group ? chat.id : nil)
    }

    private var participantList: some View {
        List {
            ForEach(participants, id: \.uid) { user in
                Button {
                    openUserProfile(profileRoute(user.uid))
                } label: {
                    HStack(spacing: 12) {
                        let name = user.name ?? AppLanguage.localized("User \(user.uid)")
                        AvatarView(
                            url: user.avatarUrl.flatMap(URL.init(string:)), displayName: name,
                            diameter: 40)
                        Text(name)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(
                            .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if participantLoadID != nil || (!participantsLoaded && participantFailure == nil) {
                ProgressView("Loading participants…")
            } else if let participantFailure {
                Text(participantFailure).foregroundStyle(.secondary)
                Button("Retry") { participantRequest += 1 }
            } else if participants.isEmpty {
                Text("No participants").foregroundStyle(.secondary)
            } else if participantCursor != nil {
                Button("Load More Participants") { participantRequest += 1 }
            } else {
                Text("All participants loaded").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Participants")
        .task(id: participantRequest) { await loadParticipants() }
    }

    private func attachmentLink(_ title: LocalizedStringKey, kind: ChatAttachmentKind) -> some View
    {
        NavigationLink {
            ChatAttachmentsView(
                store: store, chatID: chat.id, kind: kind,
                onOpenMessage: { threadMessageTarget = $0 }, threadID: threadID)
        } label: {
            Text(title)
        }
    }

    private func loadRoot() async {
        guard root == nil, isCurrentAccount, !Task.isCancelled else { return }
        rootFailed = false
        do {
            let response = try await store.threadRoot(
                for: .init(chatID: chat.id, threadID: threadID))
            try Task.checkCancellation()
            guard isCurrentAccount else { return }
            fetchedRoot = response
        } catch is CancellationError {
        } catch {
            guard isCurrentAccount, !Task.isCancelled else { return }
            rootFailed = true
        }
    }

    private func loadParticipants() async {
        guard isCurrentAccount, !Task.isCancelled,
            !participantsLoaded || participantCursor != nil
        else { return }
        let loadID = UUID()
        participantLoadID = loadID
        participantFailure = nil
        defer {
            if participantLoadID == loadID { participantLoadID = nil }
        }
        do {
            let page = try await store.threadParticipants(
                chatID: chat.id, threadID: threadID, cursor: participantCursor)
            try Task.checkCancellation()
            guard isCurrentAccount, participantLoadID == loadID else { return }
            var knownUIDs = Set(participants.lazy.map(\.uid))
            for user in page.participants where knownUIDs.insert(user.uid).inserted {
                participants.append(user)
            }
            participantCursor = page.nextCursor
            participantsLoaded = true
        } catch is CancellationError {
        } catch {
            guard isCurrentAccount, !Task.isCancelled, participantLoadID == loadID else { return }
            switch error {
            case APIError.http(status: 404, body: _):
                participantFailure = AppLanguage.localized("This thread is no longer available.")
            case APIError.http(status: 403, body: _):
                participantFailure = AppLanguage.localized("You don’t have access to this thread.")
            default:
                participantFailure = AppLanguage.localized("Couldn’t load participants.")
            }
        }
    }
}

private struct ThreadNotificationControl: View {
    @StateObject private var model: ThreadSubscriptionModel

    init(store: ChatStore, chatID: String, threadID: String) {
        _model = StateObject(
            wrappedValue: ThreadSubscriptionModel(chatID: chatID, threadID: threadID, store: store))
    }

    var body: some View {
        Group {
            if let status = model.status {
                if !status.subscribed {
                    Button("Subscribe", systemImage: "bell") {
                        Task { await model.perform(.subscribe) }
                    }
                } else if status.archived {
                    Button("Unarchive", systemImage: "tray") {
                        Task { await model.perform(.unarchive) }
                    }
                } else {
                    Toggle(
                        "Notifications",
                        isOn: Binding(
                            get: { !status.muted },
                            set: { enabled in Task { await model.perform(.mute(!enabled)) } }))
                }
            } else if model.loadFailed {
                Button("Retry") { model.reload() }
            } else {
                ProgressView("Loading subscription")
            }
            if let failure = model.failureMessage {
                Text(failure).foregroundStyle(.red)
            }
        }
        .disabled(model.isMutating)
    }
}
