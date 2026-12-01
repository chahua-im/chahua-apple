#if DEBUG || TIMELINE_PROFILING
    import CoreText
    import ChahuaAPI
    import Combine
    import ImageIO
    import SwiftUI
    import UniformTypeIdentifiers
    #if os(macOS)
        import AppKit
    #endif

    /// Local-only diagnostic surface. Uses the production timeline and decoder, never production auth.
    struct TimelineBubbleFixtureView: View {
        @StateObject private var fixture = TimelineBubbleFixtureModel()
        @Environment(\.imageDetailPresenter) private var imageDetailPresenter
        @StateObject private var composerAttachments = ComposerAttachmentState()
        @State private var dark = ProcessInfo.processInfo.arguments.contains("-fixture-dark")
        @State private var handlersEnabled = true
        @State private var event = "No action"
        @State private var threadScope = false
        @State private var draft = ""
        @State private var listScope: ConversationListScope = .messages
        @State private var replyToMessage: MessagePreview?
        @State private var replyFocusRequest = 0
        @State private var scrollExperiment: TimelineDisplayScheduler?
        @State private var hasSelection = true
        @State private var showsInspector = false
        @State private var reactionDetailsMessage: MessageResponse?
        #if os(iOS)
            @State private var screenshotRequest: ConversationScreenshotRequest?
            @State private var selectionHeaderAction: MessageSelectionAction?
            @State private var preparedSelection = false
            @StateObject private var screenshotMediaContext = AppMediaContext(
                namespace: "screenshot-fixture")
        #endif

        private var showsSelectionFixture: Bool {
            ProcessInfo.processInfo.arguments.contains("-fixture-selection")
        }

        var body: some View {
            if ProcessInfo.processInfo.arguments.contains("-fixture-split") {
                ChatSplitLayout(hasSelection: hasSelection) { _ in
                    VStack(alignment: .leading, spacing: 0) {
                        ConversationListHeader(
                            selection: $listScope,
                            account: {
                                Menu {
                                    Text(verbatim: "Alex")
                                } label: {
                                    AvatarView(
                                        url: ProcessInfo.processInfo.environment[
                                            "CHAHUA_FIXTURE_AVATAR"
                                        ].map { URL(fileURLWithPath: $0) },
                                        displayName: "Alex", diameter: 26)
                                }
                            },
                            actions: {
                                Button {
                                    event = "New message"
                                } label: {
                                    Label("New message", systemImage: "plus")
                                }
                            })
                        VStack(alignment: .leading, spacing: 16) {
                            Button {
                                hasSelection = true
                            } label: {
                                Label {
                                    Text(verbatim: "Native bubble timeline")
                                } icon: {
                                    Image(systemName: "bubble.left.and.bubble.right")
                                }
                            }
                            Text(verbatim: "Drag the divider to resize the sidebar.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Chat information") { showsInspector.toggle() }
                            Spacer()
                        }
                        .padding(16)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } detail: { _ in
                    ChatInspectorLayout(isPresented: $showsInspector) {
                        Group {
                            if hasSelection {
                                timelineContent
                            } else {
                                Text("Select a conversation")
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                        .modifier(
                            ChatHeaderOverlay(isVisible: hasSelection) {
                                ChatFloatingHeader(
                                    title: "Native bubble timeline",
                                    onClose: { hasSelection = false },
                                    onOpenInfo: { showsInspector.toggle() },
                                    isInspectorPresented: showsInspector
                                ) {
                                    AvatarView(
                                        url: nil, displayName: "Native bubble timeline",
                                        diameter: ChatFloatingHeader<EmptyView>.avatarDiameter)
                                }
                                #if os(macOS)
                                    .padding(.horizontal, 16)
                                #else
                                    .padding(.horizontal, 12)
                                    .padding(.top, ChatSplitMetrics.outerInset)
                                #endif
                            })
                    } inspector: {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack {
                                Text("Chat Info").font(.headline)
                                Spacer()
                                Button("Close") { showsInspector = false }
                            }
                            diagnosticControls
                            Spacer()
                        }
                        .padding(20)
                    }
                }
                .frame(minWidth: 900, minHeight: 600)
                .preferredColorScheme(dark ? .dark : .light)
            } else {
                timelineContent
            }
        }

        private var timelineContent: some View {
            VStack(spacing: 0) {
                if !ProcessInfo.processInfo.arguments.contains("-fixture-split")
                    && !showsSelectionFixture
                {
                    diagnosticControls
                }
                if let model = fixture.timeline {
                    #if os(macOS)
                        ConversationTimelineView(
                            model: model,
                            initialPosition: ProcessInfo.processInfo.environment[
                                "CHAHUA_FIXTURE_MESSAGE"
                            ].flatMap(MessageID.init).map(TimelineInitialPosition.message)
                                ?? .liveEdge,
                            actions: actions,
                            interactionContext: .init(
                                canWrite: handlersEnabled, isAdmin: true, isThreadView: threadScope)
                        )
                        .id(ObjectIdentifier(model))
                        .modifier(fixtureComposer(model: model))
                    #else
                        MessageSelectionHost(model: model, actions: actions) { selectionActions in
                            MessageInteractionHost(
                                model: model,
                                context: .init(
                                    canWrite: handlersEnabled, isAdmin: true,
                                    isThreadView: threadScope),
                                actions: selectionActions
                            ) { interactiveActions in
                                ConversationTimelineView(
                                    model: model,
                                    initialPosition: ProcessInfo.processInfo.environment[
                                        "CHAHUA_FIXTURE_MESSAGE"
                                    ].flatMap(MessageID.init).map(TimelineInitialPosition.message)
                                        ?? .liveEdge,
                                    actions: interactiveActions
                                )
                                .id(ObjectIdentifier(model))
                                .modifier(
                                    fixtureComposer(model: model, selection: interactiveActions)
                                )
                                .onChange(of: model.rows, initial: true) { _, rows in
                                    guard showsSelectionFixture, !preparedSelection else { return }
                                    let messages = rows.compactMap { row -> MessageResponse? in
                                        guard case .message(let row) = row,
                                            let message = row.entry.remoteMessage,
                                            model.canSelectMessage(message)
                                        else { return nil }
                                        return message
                                    }
                                    guard messages.count >= 5 else { return }
                                    preparedSelection = true
                                    for message in messages.dropFirst().prefix(4) {
                                        interactiveActions.toggleMessageSelection?(message)
                                    }
                                    Task { await model.jumpToMessage(messages[4].id) }
                                }
                            }
                        }
                    #endif
                } else if let error = fixture.error {
                    Text(error).textSelection(.enabled).padding()
                } else {
                    ProgressView {
                        Text(verbatim: "Generating local fixtures")
                    }
                }
            }
            .preferredColorScheme(dark ? .dark : .light)
            .navigationTitle(Text(verbatim: "Native bubble timeline"))
            .frame(minWidth: 300, minHeight: 400)
            .task {
                fixture.prepare()
                #if os(iOS)
                    if ProcessInfo.processInfo.arguments.contains("-fixture-screenshot") {
                        generateScreenshot()
                    }
                #endif
            }
            #if os(iOS)
                .modifier(ConversationScreenshotPresentation(request: $screenshotRequest))
                .environment(\.mediaContext, screenshotMediaContext)
                .onPreferenceChange(MessageSelectionActionKey.self) { selectionHeaderAction = $0 }
                .modifier(
                    ChatHeaderOverlay(isVisible: showsSelectionFixture) {
                        ChatFloatingHeader(
                            title: "Native bubble timeline",
                            onEndSelection: selectionHeaderAction?.perform
                        ) {
                            AvatarView(
                                url: nil, displayName: "Native bubble timeline", diameter: 38)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    })
            #endif
            .sheet(
                isPresented: Binding(
                    get: { reactionDetailsMessage != nil },
                    set: { if !$0 { reactionDetailsMessage = nil } })
            ) {
                if let message = reactionDetailsMessage {
                    ReactionDetailsView(chatID: message.chatId, messageID: message.id) {
                        try await fixture.reactionClient.getReactionDetails(
                            chatID: message.chatId, messageID: message.id)
                    }
                }
            }
            #if os(macOS)
                .task {
                    if ProcessInfo.processInfo.arguments.contains("-fixture-autoscroll") {
                        try? await Task.sleep(for: .seconds(5))
                        if !Task.isCancelled { startScrollExperiment() }
                    }
                }
                .onDisappear {
                    scrollExperiment?.cancel()
                    scrollExperiment = nil
                }
            #endif
            .alert(
                "Couldn’t update reaction",
                isPresented: Binding(
                    get: { fixture.reactions.error != nil },
                    set: { if !$0 { fixture.reactions.error = nil } }
                )
            ) {
                Button("OK") { fixture.reactions.error = nil }
            } message: {
                Text(fixture.reactions.error ?? "")
            }
        }

        private func fixtureComposer(
            model: ConversationTimelineModel, selection: TimelineBubbleActions? = nil
        ) -> some ViewModifier {
            ChatComposerOverlay {
                #if os(iOS)
                    if let selection, selection.isSelectingMessages {
                        MessageSelectionToolbarIOS(
                            count: selection.selectedMessageIDs.count,
                            canDelete: !selection.selectedMessageIDs.isEmpty,
                            canForward: !selection.selectedMessageIDs.isEmpty
                                && !selection.isSelectionBusy,
                            isDeleting: false,
                            onDelete: { event = "Delete: \(selection.selectedMessageIDs.count)" },
                            onLongScreenshot: {
                                generateScreenshot(messages: selection.selectionMessages)
                            },
                            onForward: { event = "Forward: \(selection.selectedMessageIDs.count)" }
                        )
                        .preference(
                            key: MessageSelectionActionKey.self,
                            value: MessageSelectionAction(
                                conversation: .init(chatID: model.chatID, threadID: model.threadID),
                                count: selection.selectedMessageIDs.count,
                                perform: { selection.endMessageSelection?() }))
                    } else {
                        fixtureComposerInput(model: model)
                    }
                #else
                    fixtureComposerInput(model: model)
                #endif
            }
        }

        private func fixtureComposerInput(model: ConversationTimelineModel) -> some View {
            MessageComposerView(
                text: $draft,
                attachmentState: composerAttachments,
                maxHeight: 160,
                isEnabled: true,
                canSend: true,
                onSubmit: { text in
                    event = "Submitted: \(text)" + (replyToMessage.map { " → \($0.id)" } ?? "")
                    draft = ""
                    replyToMessage = nil
                    return true
                },
                replyToMessage: replyToMessage,
                replyFocusRequest: replyFocusRequest,
                onCancelReply: { replyToMessage = nil },
                onOpenReply: { id in Task { await model.jumpToMessage(id) } },
                onSearchMembers: { query in fixture.members(matching: query) }
            )
        }

        private var diagnosticControls: some View {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $dark) { Text(verbatim: "Dark") }
                Toggle(isOn: $handlersEnabled) { Text(verbatim: "Action hooks") }
                Toggle(isOn: $threadScope) { Text(verbatim: "Thread scope") }
                    .onChange(of: threadScope) { _, value in fixture.setThreadScope(value) }
                HStack {
                    Button {
                        fixture.queue()
                    } label: {
                        Text(verbatim: "Queue")
                    }
                    .disabled(fixture.hasQueued)
                    Button {
                        fixture.setPendingPhase(.preparing(progress: [:]))
                    } label: {
                        Text(verbatim: "Prepare")
                    }
                    Button {
                        fixture.setPendingPhase(.sending)
                    } label: {
                        Text(verbatim: "Sending")
                    }
                    Button {
                        fixture.setPendingPhase(
                            .failed(
                                .init(stage: .create, reason: .network, retry: .automatic),
                                nextRetry: nil))
                    } label: {
                        Text(verbatim: "Fail")
                    }
                    Button {
                        fixture.acknowledge()
                    } label: {
                        Text(verbatim: "Acknowledge")
                    }
                }
                Button {
                    fixture.reactionClient.failNextMutation = true
                } label: {
                    Text(verbatim: "Fail next reaction")
                }
                #if os(iOS)
                    Button("Long Screenshot") { generateScreenshot() }
                        .disabled(fixture.timeline == nil)
                #endif
                #if os(macOS)
                    Button {
                        if let current = scrollExperiment {
                            current.cancel()
                            scrollExperiment = nil
                            event = "Sweep stopped"
                        } else {
                            startScrollExperiment()
                        }
                    } label: {
                        Text(
                            verbatim: scrollExperiment == nil
                                ? "Run scroll sweep (1,200 frames)" : "Stop scroll sweep")
                    }
                    .disabled(fixture.timeline == nil)
                #endif
                Text(event).font(.caption).lineLimit(2)
            }
            .padding(8)
        }

        #if os(iOS)
            private func generateScreenshot(messages: [MessageResponse]? = nil) {
                guard let model = fixture.timeline else { return }
                let selected = messages ?? fixture.screenshotMessages()
                var request = ConversationScreenshotRequest(
                    messages: selected,
                    chat: ChatListItem(
                        id: model.chatID, name: "Native bubble timeline",
                        unreadCount: 0, archived: false, kind: .group),
                    threadID: threadScope ? "1" : nil, threadRoot: nil,
                    title: "Native bubble timeline", currentUserID: 1, isDark: dark,
                    showAllAvatars: false, showsMessageDetails: true,
                    language: AppLanguage.selected.rawValue,
                    locale: AppLanguage.selected.locale,
                    timeZone: TimeZone(secondsFromGMT: 0)!)
                request.gapsBeforeMessages = ConversationScreenshotGap.between(
                    selected: selected, loaded: fixture.screenshotLoadedMessages)
                screenshotRequest = request
            }
        #endif

        #if os(macOS)
            // Exercise the production scrollWheel path without accessibility permissions
            // or changing host geometry. SwiftUI has no equivalent native-input driver.
            private func startScrollExperiment() {
                guard scrollExperiment == nil else { return }
                func table(in view: NSView) -> NSTableView? {
                    if let table = view as? NSTableView { return table }
                    for child in view.subviews {
                        if let found = table(in: child) { return found }
                    }
                    return nil
                }
                guard let root = NSApp.keyWindow?.contentView,
                    let table = table(in: root), let scroll = table.enclosingScrollView
                else {
                    event = "No native timeline found"
                    return
                }
                let scheduler = TimelineDisplayScheduler(view: scroll)
                scrollExperiment = scheduler
                var minimum = scroll.contentView.bounds.minY
                var maximum = minimum
                var tick = 0
                event = "Scrolling: two display-linked up/down passes"
                // Fixed deltas at display cadence, not a sleep after event handling.
                // Neither the SwiftUI state nor console output changes per tick.
                @MainActor func step() {
                    guard tick < 1200 else {
                        event = "Sweep finished: \(Int(maximum - minimum)) pt traversed"
                        scrollExperiment = nil
                        return
                    }
                    let delta: Int32 = (tick / 300) % 2 == 0 ? 24 : -24
                    guard
                        let cgEvent = CGEvent(
                            scrollWheelEvent2Source: nil, units: .pixel,
                            wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0),
                        let wheel = NSEvent(cgEvent: cgEvent)
                    else {
                        event = "Could not create scroll event"
                        scrollExperiment = nil
                        return
                    }
                    scroll.scrollWheel(with: wheel)
                    minimum = min(minimum, scroll.contentView.bounds.minY)
                    maximum = max(maximum, scroll.contentView.bounds.minY)
                    tick += 1
                    scheduler.request(step)
                }
                scheduler.request(step)
            }
        #endif

        private var actions: TimelineBubbleActions {
            guard handlersEnabled else { return .init() }
            var result = TimelineBubbleActions()
            #if os(iOS)
                result.isSelectionBusy = screenshotRequest != nil
                result.retainsSelectionOnDisappear = screenshotRequest != nil
            #endif
            result.pendingReactionMessageIDs = fixture.reactions.pendingMessageIDs
            result.openReactionDetails = { reactionDetailsMessage = $0 }
            result.toggleReaction = { row, emoji in
                guard let message = row.entry.remoteMessage else { return }
                Task {
                    await fixture.reactions.toggle(message: message, emoji: emoji, currentUserID: 1)
                }
            }
            result.openMedia = { gallery in
                var gallery = gallery
                gallery.conversationTitle = "Native bubble timeline"
                event = "Media: \(gallery.messageID), \(gallery.items.count) images"
                imageDetailPresenter?.present(gallery)
            }
            result.replyToMessage = {
                replyToMessage = $0.replyPreview
                replyFocusRequest &+= 1
            }
            result.openReply = { id in Task { await fixture.timeline?.jumpToMessage(id) } }
            result.openThread = { event = "Thread: \($0)" }
            result.openLink = { event = "Link: \($0.absoluteString)" }
            result.openMention = { event = "Mention: \($0)" }
            return result
        }
    }

    @MainActor
    private final class TimelineBubbleFixtureModel: ObservableObject, TimelineMessageSource {
        @Published var timeline: ConversationTimelineModel?
        @Published var error: String?
        @Published var hasQueued = false
        let store = ConversationMessageStore()
        let reactionClient = FixtureReactionClient()
        let reactions: MessageReactionController
        private var reactionObservation: AnyCancellable?
        private var messages: [MessageResponse] = []
        private let decoder: JSONDecoder = {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return decoder
        }()

        init() {
            reactions = MessageReactionController(
                apiClient: reactionClient, messageStore: store, onInvalidToken: {})
            reactionObservation = reactions.objectWillChange.sink { [weak self] in
                self?.objectWillChange.send()
            }
        }

        var screenshotLoadedMessages: [MessageResponse] {
            messages.filter { !$0.isDeleted && $0.messageType != .system }
        }

        func screenshotMessages() -> [MessageResponse] {
            var selected = Array(messages.prefix(7))
            if let animation = messages.first(where: {
                $0.attachments.contains { $0.kind == "image/gif" }
            }) {
                selected.append(animation)
            }
            if let sticker = messages.first(where: { $0.messageType == .sticker }) {
                selected.append(sticker)
            }
            if let reactions = messages.first(where: { !$0.reactions.isEmpty }) {
                selected.append(reactions)
            }
            if ProcessInfo.processInfo.environment["CHAHUA_FIXTURE_VIDEO"] != nil,
                let video = messages.first(where: {
                    $0.attachments.contains { $0.kind.hasPrefix("video/") }
                })
            {
                selected.append(video)
            }
            return selected
        }

        func prepare() {
            guard timeline == nil, error == nil else { return }
            do {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                    "chahua-bubble-fixtures", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                let sizes = [(1600, 900), (900, 1600), (40, 40), (2400, 100), (100, 2400)]
                var media: [[String: Any]] = []
                for (index, size) in sizes.enumerated() {
                    let url = directory.appendingPathComponent("image-\(index).png")
                    try generateImage(
                        url: url, type: UTType.png.identifier, width: size.0, height: size.1,
                        number: index)
                    media.append(
                        attachment(url: url, id: "image-\(index)", width: size.0, height: size.1))
                }
                let gif = directory.appendingPathComponent("animated.gif")
                try generateImage(
                    url: gif, type: UTType.gif.identifier, width: 240, height: 180, number: 5,
                    frames: 4)
                media.append(
                    attachment(url: gif, id: "animated", width: 240, height: 180, kind: "image/gif")
                )
                let heic = directory.appendingPathComponent("native.heic")
                try generateImage(
                    url: heic, type: UTType.heic.identifier, width: 320, height: 240, number: 6)
                media.append(
                    attachment(url: heic, id: "heic", width: 320, height: 240, kind: "image/heic"))
                var objects: [[String: Any]] = []
                let texts = [
                    "Hello", "Hello", "First line\n第二行 👨‍👩‍👧‍👦\nFinal line",
                    String(repeating: "x", count: 160),
                    """
                    **Bold __italic__** ~~strike~~ and `code`; literal *markup*.
                    @[uid:2] @[uid:99] [Example](https://example.com/path).
                    ||Hidden text with **formatting** and [a link](https://example.com)||

                    - First item
                    - Second item
                      1. Nested ordered item

                    ```swift
                    let greeting = "Hello 👋"
                    let longLine = "Horizontal code scrolling keeps this deliberately long source line inside the message bubble."
                    ```
                    """,
                ]
                for (index, text) in texts.enumerated() {
                    objects.append(object(index: index, text: text))
                }
                for attachment in media {
                    objects.append(
                        object(index: objects.count, text: "", attachments: [attachment]))
                }
                var unknown = media[0]
                unknown.removeValue(forKey: "width")
                unknown.removeValue(forKey: "height")
                objects.append(
                    object(
                        index: objects.count, text: "Unknown dimensions remain square",
                        attachments: [unknown]))
                let broken = attachment(
                    url: directory.appendingPathComponent("missing.png"), id: "missing", width: 200,
                    height: 150)
                objects.append(
                    object(
                        index: objects.count, text: "Missing image retains its frame",
                        attachments: [broken]))
                for count in [2, 3, 4, 5, 6, 7, 20] {
                    let attachments = (0..<count).map { index -> [String: Any] in
                        var item = media[index % media.count]
                        item["id"] = "gallery-\(count)-\(index)"
                        return item
                    }
                    var item = object(
                        index: objects.count,
                        text: "Gallery \(count): caption with reply and thread",
                        attachments: attachments)
                    item["replyToMessage"] = [
                        "id": "999999999", "clientGeneratedId": "quoted-client",
                        "createdAt": "2026-09-01T12:00:00Z", "sender": sender(2),
                        "messageType": "text", "attachments": [["kind": "image/png"]],
                        "mentions": [], "isDeleted": false,
                        "message": "A quoted message with enough text to exercise truncation.",
                    ]
                    item["threadInfo"] = ["replyCount": count]
                    item["isEdited"] = true
                    objects.append(item)
                }
                for count in [0, 1, 5] {
                    var item = object(index: objects.count, text: "", attachments: [media[0]])
                    item["sender"] = sender(1)
                    item["threadInfo"] = ["replyCount": count]
                    item["isEdited"] = true
                    objects.append(item)
                }
                for deleted in [false, true] {
                    var item = object(
                        index: objects.count,
                        text: "A text reply with @[uid:2] and https://example.com")
                    item["replyToMessage"] = [
                        "id": "1", "clientGeneratedId": "fixture-client-0",
                        "createdAt": "2026-09-01T12:00:00Z", "sender": sender(2),
                        "messageType": "text", "attachments": [], "mentions": [],
                        "isDeleted": deleted, "message": "Hello",
                    ]
                    objects.append(item)
                }
                let reactions: [[String: Any]] = [
                    [
                        "emoji": "👍", "count": 8, "reactedByMe": true,
                        "reactors": (1...5).map { ["uid": $0, "name": "Reactor \($0)"] },
                    ],
                    ["emoji": "❤️", "count": 3, "reactedByMe": false],
                    ["emoji": "🎉", "count": 2], ["emoji": "👀", "count": 1],
                    ["emoji": "😂", "count": 1], ["emoji": "🔥", "count": 1],
                ]
                for outgoing in [false, true] {
                    var item = object(index: objects.count, text: "Reactions wrap below the bubble")
                    item["sender"] = sender(outgoing ? 1 : 2)
                    item["reactions"] = reactions
                    objects.append(item)
                    var sticker = object(index: objects.count, text: "")
                    sticker["sender"] = sender(outgoing ? 1 : 2)
                    sticker["messageType"] = "sticker"
                    sticker["sticker"] = [
                        "id": "fixture-sticker", "emoji": "🎉", "createdAt": "2026-09-01T12:00:00Z",
                        "media": [
                            "id": "sticker-media",
                            "url": ProcessInfo.processInfo.environment[
                                "CHAHUA_FIXTURE_STICKER_VIDEO"]
                                ?? gif.absoluteString,
                            "contentType":
                                ProcessInfo.processInfo.environment["CHAHUA_FIXTURE_STICKER_VIDEO"]
                                == nil
                                ? "image/gif" : "video/webm",
                            "size": 1, "width": 240, "height": 180,
                        ],
                    ]
                    sticker["reactions"] = reactions
                    sticker["replyToMessage"] = [
                        "id": "999999999", "clientGeneratedId": "quoted-client",
                        "createdAt": "2026-09-01T12:00:00Z", "sender": sender(2),
                        "messageType": "text", "attachments": [], "mentions": [],
                        "isDeleted": false, "message": "A sticker reply uses the same preview.",
                    ]
                    sticker["threadInfo"] = ["replyCount": 3]
                    objects.append(sticker)
                    var unsupported = object(index: objects.count, text: "")
                    unsupported["sender"] = sender(outgoing ? 1 : 2)
                    unsupported["messageType"] = "file"
                    unsupported["reactions"] = [["emoji": "👍", "count": 2]]
                    objects.append(unsupported)
                }
                let video = attachment(
                    url: ProcessInfo.processInfo.environment["CHAHUA_FIXTURE_VIDEO"]
                        .flatMap(URL.init(string:))
                        ?? directory.appendingPathComponent("placeholder.mp4"),
                    id: "video-placeholder", width: 320, height: 180, kind: "video/mp4")
                objects.append(
                    object(
                        index: objects.count, text: "Video stays a placeholder",
                        attachments: [video]))
                for name in ["Ada", "", "System"] {
                    var item = object(
                        index: objects.count,
                        text: "joined the chat\nSystem messages have no avatar or bubble background"
                    )
                    item["messageType"] = "system"
                    item["sender"] = ["uid": 2, "name": name, "gender": 0]
                    item["isDeleted"] = name == "System"
                    objects.append(item)
                }
                let description = """
                    How we trimmed launch work, lazy-loaded the sidebar \
                    and moved sync off the main thread.
                    """
                for (outgoing, summary): (Bool, String?) in [
                    (false, description), (true, description), (false, nil),
                ] {
                    let destination = "https://blog.example.net/perf"
                    var item = object(
                        index: objects.count, text: "Worth a read before Friday\n\(destination)")
                    item["sender"] = sender(outgoing ? 1 : 2)
                    var preview: [String: Any] = [
                        "url": destination, "status": "ready", "title": "Cutting cold start by 40%",
                    ]
                    preview["description"] = summary
                    item["metadata"] = ["linkPreviews": [preview]]
                    objects.append(item)
                }
                if let count = ProcessInfo.processInfo.environment["CHAHUA_PERFORMANCE_ROWS"]
                    .flatMap(Int.init)
                {
                    let templates = objects
                    for index in objects.count..<max(objects.count, count) {
                        var item = templates[(index - templates.count) % templates.count]
                        let identity = object(index: index, text: "")
                        for key in ["id", "clientGeneratedId", "createdAt"] {
                            item[key] = identity[key]
                        }
                        // Vary wrapping throughout the list, not just in the first screen.
                        if item["messageType"] as? String == "text",
                            let text = item["message"] as? String, !text.isEmpty
                        {
                            item["message"] = [
                                text,
                                String(
                                    repeating:
                                        "Wrapped selectable text with different line lengths. ",
                                    count: [0, 1, 4, 12][index % 4]),
                            ].joined(separator: "\n")
                        }
                        objects.append(item)
                    }
                }
                messages = try objects.map {
                    try decoder.decode(
                        MessageResponse.self, from: JSONSerialization.data(withJSONObject: $0))
                }
                reactionClient.install(messages)
                timeline = ConversationTimelineModel(
                    chatID: "bubble-fixtures", currentUserID: 1, isGroupChat: true, source: self,
                    messageStore: store)
            } catch { self.error = "Fixture generation failed: \(error)" }
        }

        func queue() {
            guard let timeline, !hasQueued else { return }
            hasQueued = true
            store.replacePending(
                chatID: "bubble-fixtures", threadID: timeline.threadID,
                with: [
                    PendingOutgoingMessage(
                        chatID: "bubble-fixtures", threadID: timeline.threadID,
                        clientGeneratedID: "diagnostic-pending",
                        body: .init(
                            messageType: .text, clientGeneratedId: "diagnostic-pending",
                            message: "Pending acknowledgement retains row identity"),
                        enqueuedAt: Date(), senderID: 1, phase: .queued(blockedBy: nil))
                ])
            timeline.revealLatestAfterSend()
        }

        func setPendingPhase(_ phase: OutboxPhase) {
            let threadID = timeline?.threadID
            var pending = store.pending(chatID: "bubble-fixtures", threadID: threadID)
            guard let index = pending.firstIndex(where: { $0.id == "diagnostic-pending" })
            else { return }
            pending[index].phase = phase
            store.replacePending(chatID: "bubble-fixtures", threadID: threadID, with: pending)
        }

        func acknowledge() {
            do {
                var value = object(index: 100, text: "Acknowledged without a duplicate row")
                value["clientGeneratedId"] = "diagnostic-pending"
                value["sender"] = sender(1)
                value["createdAt"] = ISO8601DateFormatter().string(from: Date())
                if let threadID = timeline?.threadID { value["replyRootId"] = threadID }
                let message = try decoder.decode(
                    MessageResponse.self, from: JSONSerialization.data(withJSONObject: value))
                store.replacePending(
                    chatID: message.chatId, threadID: message.replyRootId,
                    with: store.pending(chatID: message.chatId, threadID: message.replyRootId)
                        .filter { $0.id != message.clientGeneratedId },
                    acknowledging: message)
            } catch { self.error = String(describing: error) }
        }
        func setThreadScope(_ enabled: Bool) {
            timeline = ConversationTimelineModel(
                chatID: "bubble-fixtures", currentUserID: 1, isGroupChat: true, source: self,
                messageStore: store, threadID: enabled ? "fixture-root" : nil)
        }

        func members(matching query: ListMembersQuery) -> [MemberResponse] {
            // Reuse this diagnostic conversation's senders, without another fixture.
            var senders: [Int32: MemberResponse] = [:]
            for message in messages {
                let sender = message.sender
                senders[sender.uid] = MemberResponse(
                    uid: sender.uid, username: sender.name, avatarUrl: sender.avatarUrl)
            }
            let prefix = (query.q ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return Array(
                senders.values.filter {
                    (query.after == nil || $0.uid > query.after!)
                        && (prefix.isEmpty || ($0.username ?? "").lowercased().hasPrefix(prefix)
                            || (query.mode == "submitted" && String($0.uid) == prefix))
                }.sorted { $0.uid < $1.uid }.prefix(max(0, query.limit)))
        }

        func fetchMessages(chatID: String, query: ListMessagesQuery) async throws -> TimelinePage {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try JSONSerialization.data(withJSONObject: [
                "messages": try messages.map { message in
                    var object =
                        try JSONSerialization.jsonObject(with: encoder.encode(message))
                        as! [String: Any]
                    if let threadID = query.threadID { object["replyRootId"] = threadID }
                    return object
                },
                "olderCursor": NSNull(), "newerCursor": NSNull(), "nextCursor": NSNull(),
                "prevCursor": NSNull(),
            ])
            return TimelinePage(response: try decoder.decode(ListMessagesResponse.self, from: data))
        }

        private func sender(_ id: Int) -> [String: Any] {
            ["uid": id, "gender": 0, "name": id == 1 ? "Me" : "Ada"]
        }
        private func object(index: Int, text: String, attachments: [[String: Any]] = []) -> [String:
            Any]
        {
            [
                // Message IDs are decimal snowflakes on the wire; index order is server order.
                "id": "\(index + 1)", "clientGeneratedId": "fixture-client-\(index)",
                "chatId": "bubble-fixtures", "messageType": "text",
                "sender": sender(index % 2 == 0 ? 2 : 1),
                "createdAt": ISO8601DateFormatter().string(
                    from: Date(timeIntervalSince1970: 1_788_264_000 + Double(index))),
                "isEdited": false, "isDeleted": false, "hasAttachments": !attachments.isEmpty,
                "attachments": attachments, "reactions": [],
                "mentions": [["uid": 2, "gender": 0, "username": "Ada"]], "message": text,
            ]
        }
        private func attachment(
            url: URL, id: String, width: Int, height: Int, kind: String = "image/png"
        ) -> [String: Any] {
            [
                "id": id, "url": url.absoluteString, "kind": kind, "size": 1,
                "fileName": url.lastPathComponent, "width": width, "height": height,
            ]
        }

        private func generateImage(
            url: URL, type: String, width: Int, height: Int, number: Int, frames: Int = 1
        ) throws {
            guard
                let destination = CGImageDestinationCreateWithURL(
                    url as CFURL, type as CFString, frames, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            if frames > 1 {
                CGImageDestinationSetProperties(
                    destination,
                    [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
                        as CFDictionary)
            }
            for frame in 0..<frames {
                guard
                    let context = CGContext(
                        data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    )
                else { throw CocoaError(.fileWriteUnknown) }
                let shade = CGFloat((number + frame) % 10) / 10
                context.setFillColor(
                    CGColor(red: 0.3 + shade * 0.5, green: 0.75 - shade * 0.4, blue: 0.65, alpha: 1)
                )
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                let label = NSAttributedString(
                    string: "Fixture \(number) / frame \(frame)",
                    attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String):
                            CTFontCreateWithName(
                                "Helvetica" as CFString, CGFloat(min(width, height)) / 8, nil),
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
                            gray: 0, alpha: 1),
                    ])
                context.textPosition = CGPoint(x: 8, y: 8)
                CTLineDraw(CTLineCreateWithAttributedString(label), context)
                guard let cgImage = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
                let properties: [CFString: Any] =
                    frames > 1
                    ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.3]] : [:]
                CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
            }
            guard CGImageDestinationFinalize(destination) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }
#endif
