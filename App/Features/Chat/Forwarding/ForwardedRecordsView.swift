import ChahuaAPI
import SwiftUI

/// Read-only captured records rendered by the same timeline as a conversation.
/// Child navigation shares root authority and leaves the underlying chat intact.
struct ForwardedRecordsView: View {
    @StateObject private var session: ForwardedRecordsSession
    private let key: ForwardedRecordsSession.Key
    @State private var childBundleID: String?
    @State private var presentedGalleryID: UUID?
    @State private var profileRoute: UserProfileRoute?
    @State private var profileChat: ChatListItem?
    @State private var presentedFile: AttachmentResponse?
    @State private var presentedFileMessageID: MessageID?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.imageDetailPresenter) private var imageDetailPresenter
    @Environment(\.openURL) private var openURL
    @Environment(\.pushSplitDetail) private var pushSplitDetail

    init(
        store: ChatStore, chatID: String, messageID: MessageID, bundleID: String? = nil
    ) {
        _session = StateObject(
            wrappedValue: ForwardedRecordsSession(
                store: store, root: .chat(chatID: chatID, messageID: messageID)))
        key = .init(bundleID: bundleID)
    }

    init(store: ChatStore, savedMessageID: String, bundleID: String? = nil) {
        _session = StateObject(
            wrappedValue: ForwardedRecordsSession(
                store: store, root: .saved(messageID: savedMessageID)))
        key = .init(bundleID: bundleID)
    }

    init(session: ForwardedRecordsSession, bundleID: String?) {
        _session = StateObject(wrappedValue: session)
        key = .init(bundleID: bundleID)
    }

    var body: some View {
        let _ = ScrollPerformanceTrace.logChanges(Self.self)
        let _ = ScrollPerformanceTrace.event("Forwarded.Body")
        profileContent
            .modifier(ForwardedRecordsHeader())
            .environment(\.chatComposerInset, 0)
            .voicePlaybackCovered(presentedFile != nil)
            .navigationDestination(item: $childBundleID) { bundleID in
                ForwardedRecordsView(session: session, bundleID: bundleID)
            }
            .navigationDestination(item: $profileChat) { chat in
                if let uid = session.store.currentUserProfile?.uid {
                    ChatDetailPresentation(chat: chat, currentUserID: uid, store: session.store)
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { presentedFile != nil },
                    set: { if !$0 { presentedFile = nil } })
            ) {
                if let file = presentedFile {
                    NavigationStack {
                        MessageFileAttachmentView(
                            url: URL(string: file.url), fileName: file.fileName,
                            contentType: file.kind, byteCount: file.size,
                            state: file.state
                        )
                        .padding()
                        .frame(minWidth: 300, minHeight: 180)
                        .voicePlaybackHeader()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { presentedFile = nil }
                            }
                        }
                    }
                    .voicePlaybackCover { presentedFile = nil }
                }
            }
            .task(id: session.revision) {
                session.load(key)
            }
            .onAppear {
                session.setSceneActive(scenePhase == .active)
            }
            .onChange(of: scenePhase) { _, phase in
                session.setSceneActive(phase == .active)
            }
            .onReceive(session.$records) { records in
                if case .ready(let snapshot) = records[key] {
                    refreshPresentedMedia(from: snapshot)
                }
            }
            .onChange(of: session.revision) { _, _ in
                if imageDetailPresenter?.gallery?.id == presentedGalleryID {
                    imageDetailPresenter?.dismiss()
                }
                presentedGalleryID = nil
            }
    }

    @ViewBuilder
    private var profileContent: some View {
        if let currentUserID = session.store.currentUserProfile?.uid {
            content.modifier(
                UserProfilePresentation(
                    route: $profileRoute, currentUserID: currentUserID, store: session.store,
                    onOpenChat: { chat in
                        profileRoute = nil
                        if let pushSplitDetail {
                            pushSplitDetail(.conversation(chat))
                        } else {
                            profileChat = chat
                        }
                    }))
        } else {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch session.phase(for: key) {
        case .loading:
            ProgressView("Loading forwarded messages…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            VStack(spacing: ChahuaTheme.Spacing.small) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                Text("Couldn’t load forwarded messages").font(.headline)
                Text("Check your connection and try again.")
                    .foregroundStyle(ChahuaTheme.secondaryText)
                Button("Retry") { session.load(key, retry: true) }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unavailable:
            VStack(spacing: ChahuaTheme.Spacing.small) {
                Image(systemName: "lock.doc").font(.largeTitle)
                Text("Forwarded messages unavailable").font(.headline)
                Text("These forwarded messages are no longer available or you don’t have access.")
                    .foregroundStyle(ChahuaTheme.secondaryText)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready(let snapshot):
            timeline(snapshot)
        }
    }

    @ViewBuilder
    private func timeline(_ snapshot: ForwardedRecordSnapshot) -> some View {
        #if os(macOS)
            ConversationTimelineView(
                model: snapshot.timeline, loadsInitialAutomatically: false,
                actions: actions(for: snapshot), interactionContext: readOnlyContext)
        #else
            ConversationTimelineView(
                model: snapshot.timeline, loadsInitialAutomatically: false,
                actions: actions(for: snapshot))
        #endif
    }

    private func refreshPresentedMedia(from snapshot: ForwardedRecordSnapshot) {
        for case .message(let row) in snapshot.timeline.rows {
            guard let message = row.entry.presentationMessage else { continue }
            if imageDetailPresenter?.gallery?.id == presentedGalleryID {
                imageDetailPresenter?.refresh(
                    messageID: message.id.description, attachments: message.attachments)
            }
            if presentedFileMessageID == message.id, let file = presentedFile {
                presentedFile = message.attachments.first(where: { $0.id == file.id })
            }
            if let controller = VoicePlaybackSession.shared.controller,
                let identity = controller.identity, identity.captured,
                identity.chatID == message.chatId, identity.messageID == message.id
            {
                controller.receive(message)
            }
        }
    }

    private var readOnlyContext: MessageInteractionContext {
        var context = MessageInteractionContext()
        context.isReadOnly = true
        return context
    }

    private func actions(for snapshot: ForwardedRecordSnapshot) -> TimelineBubbleActions {
        var actions = TimelineBubbleActions()
        actions.interactionContext = readOnlyContext
        actions.openMention = { profileRoute = .init(uid: $0) }
        actions.openAttachment = { attachment, messageID in
            guard attachment.state == .available,
                case .ready(let current) = session.phase(for: key), current === snapshot
            else { return }
            presentedFileMessageID = messageID
            presentedFile = attachment
        }
        if let imageDetailPresenter {
            actions.openMedia = { gallery in
                guard case .ready(let current) = session.phase(for: key), current === snapshot
                else {
                    return
                }
                var gallery = gallery
                gallery.liveChatID = nil
                gallery.conversationTitle = AppLanguage.localized("Forwarded Messages")
                imageDetailPresenter.present(gallery)
                if imageDetailPresenter.gallery?.id == gallery.id {
                    presentedGalleryID = gallery.id
                }
            }
        }
        actions.openReply = { messageID in
            guard case .ready(let current) = session.phase(for: key), current === snapshot,
                snapshot.messageIDs.contains(messageID)
            else { return }
            Task { await snapshot.timeline.jumpToMessage(messageID) }
        }
        actions.openForwardedMessages = { message in
            guard case .ready(let current) = session.phase(for: key), current === snapshot,
                message.messageType == .forwarded,
                let bundleID = message.forwardedBundleId,
                snapshot.childBundleIDs.contains(bundleID)
            else { return }
            if let pushSplitDetail {
                pushSplitDetail(.records(.init(session: session, bundleID: bundleID)))
            } else {
                childBundleID = bundleID
            }
        }
        return actions
    }
}

/// Keep iOS push/swipe navigation; macOS uses the same in-pane chrome as threads.
private struct ForwardedRecordsHeader: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
            content.modifier(MacForwardedRecordsHeader())
        #else
            content
                .environment(\.chatHeaderInset, 0)
                .navigationTitle("Forwarded Messages")
                .toolbar(.visible, for: .navigationBar)
                .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
