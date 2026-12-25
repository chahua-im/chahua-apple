import ChahuaAPI
import Combine
import SwiftUI

enum ForwardDestination {
    case saved
    case conversation(ConversationListItem)

    var title: String {
        switch self {
        case .saved: AppLanguage.localized("Saved Messages")
        case .conversation(.chat(let chat)): chat.chatDisplayName
        case .conversation(.thread(let thread)): thread.chatName
        }
    }
}

/// A content-sized modal owns both destination selection and explicit-send preview.
struct ForwardDestinationPicker: View {
    enum SourceError: Error { case tooMany, unavailable }
    @StateObject private var model: ForwardDestinationPickerModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    private let onPrepared: () -> Void
    @Binding private var availableHeight: CGFloat
    @ObservedObject private var store: ChatStore
    @State private var pickerHeight: CGFloat = 560
    @State private var previewHeight: CGFloat = 0

    init(
        store: ChatStore, sources: [MessageResponse], sourceTitle: String? = nil,
        loadSources: (@MainActor () async throws -> [MessageResponse])? = nil,
        availableHeight: Binding<CGFloat>,
        onPrepared: @escaping () -> Void
    ) {
        self.store = store
        self.onPrepared = onPrepared
        _availableHeight = availableHeight
        _model = StateObject(
            wrappedValue: ForwardDestinationPickerModel(
                store: store, sources: sources, loadSources: loadSources, sourceTitle: sourceTitle))
    }

    var body: some View {
        ForwardPickerContent(
            store: store, model: model, query: $query,
            onClose: {
                model.stop()
                dismiss()
            },
            onCompleted: {
                onPrepared()
                dismiss()
            },
            onContentHeightChange: { isPreview, height in
                if isPreview {
                    previewHeight = height
                } else if height > 0 {
                    pickerHeight = height
                }
            }
        )
        .modifier(
            ForwardSheetSizing(
                contentHeight: model.selectedTarget == nil ? pickerHeight : previewHeight,
                isPreview: model.selectedTarget != nil, availableHeight: availableHeight,
                initialPreviewHeight: pickerHeight)
        )
        .alert(
            "Replace unavailable content?",
            isPresented: Binding(
                get: { model.confirmation != nil },
                set: { if !$0 { model.cancelConfirmation() } }),
            presenting: model.confirmation
        ) { confirmation in
            Button("Cancel", role: .cancel) { model.cancelConfirmation() }
            Button("Forward anyway") { model.confirm(confirmation) }
        } message: {
            Text($0.prompt)
        }
        .messageLengthConfirmation($model.lengthPrompt) { value, _ in
            model.confirmLength(value) {
                onPrepared()
                dismiss()
            }
        }
        .onAppear { model.start() }
        .interactiveDismissDisabled(model.isSubmitting)
        .onDisappear { model.stop() }
        .onChange(of: store.currentUserProfile?.uid) { _, _ in
            model.stop()
            dismiss()
        }
        .onChange(of: store.sessionRevision) { _, _ in
            model.stop()
            dismiss()
        }
        .task(id: store.canFetchHistory) {
            await model.restoreSelectedDestinationDecision()
        }
        .onChange(of: store.outgoingQueue.storageState) { _, state in
            guard state == .ready, !store.canFetchHistory else { return }
            model.retryChats()
            model.retryThreads()
        }
    }
}

@MainActor
final class ForwardDestinationPickerModel: ObservableObject {
    enum Failure: Error, LocalizedError, Equatable {
        case unavailable, stale, tooMany, topicUnavailable, threadNotDownloaded
        case loadFailed, sendFailed, networkError, busy, serviceUnavailable
        case messageTooLarge
        case restricted(SpeakingMode)
        case groupChatWriteRestricted

        var errorDescription: String? {
            switch self {
            case .unavailable:
                AppLanguage.localized(
                    "Some selected messages cannot be forwarded. Close this picker and select again."
                )
            case .stale:
                AppLanguage.localized(
                    "Some selected messages are no longer available. Close this picker and select again."
                )
            case .tooMany:
                AppLanguage.localized("You can forward at most 100 messages at once.")
            case .topicUnavailable:
                AppLanguage.localized("This thread no longer has messages that can be forwarded.")
            case .threadNotDownloaded:
                AppLanguage.localized("This entire thread is not downloaded.")
            case .loadFailed:
                AppLanguage.localized(
                    "Could not reload the messages. Choose a destination to retry.")
            case .sendFailed:
                AppLanguage.localized("Could not forward these messages. Try again.")
            case .messageTooLarge:
                AppLanguage.localized("Message text exceeds the 64 KiB limit.")
            case .networkError:
                AppLanguage.localized(
                    "Could not confirm forwarding. Check your connection and try again.")
            case .busy:
                AppLanguage.localized("Forwarding is busy. Try again.")
            case .serviceUnavailable:
                AppLanguage.localized("Forwarding is temporarily unavailable. Try again.")
            case .restricted(let mode):
                mode.restrictionExplanation
            case .groupChatWriteRestricted:
                AppLanguage.localized("Your user group cannot post in group chats.")
            }
        }
    }

    struct Confirmation {
        let id = UUID()
        let target: ForwardDestination
        let sources: [MessageResponse]
        let replacements: [String: String]
        let pendingReplacements: [String: String]

        var pendingAudio: Bool { pendingReplacements.values.contains("pendingAudio") }
        var nestedForward: Bool { pendingReplacements.values.contains("nestedForward") }

        var prompt: String {
            if pendingAudio && nestedForward {
                return AppLanguage.localized(
                    "Audio still processing and deeply nested forwarded messages will be replaced with placeholders. Continue forwarding?"
                )
            }
            if pendingAudio {
                return AppLanguage.localized(
                    "Audio still processing will be replaced with a placeholder. Continue forwarding?"
                )
            }
            return AppLanguage.localized(
                "Deeply nested forwarded messages will be replaced with placeholders. Continue forwarding?"
            )
        }
    }

    @Published private(set) var failure: Failure?
    @Published private(set) var confirmation: Confirmation?
    @Published private(set) var selectedTarget: ForwardDestination?
    @Published private(set) var isResolving = false
    @Published private(set) var isSubmitting = false
    @Published private(set) var chatsLoading = false
    @Published private(set) var threadsLoading = false
    @Published private(set) var isLoadingSavedPage = false
    @Published var comment = "" {
        didSet { if oldValue != comment { lengthPrompt = nil } }
    }
    @Published var lengthPrompt: MessageTextPolicy.Prompt?
    @Published private(set) var previewMessage: MessageResponse?
    @Published private(set) var previewRecords: [MessageResponse] = []
    @Published private var submission: Submission?
    @Published private var targetRejected = false

    private struct Submission {
        let params: SendForwardParams
        let comment: String
        var confirmed = false
    }

    private let store: ChatStore
    private let sources: [MessageResponse]
    private let loadSources: (@MainActor () async throws -> [MessageResponse])?
    private let accountID: Int32?
    private let sessionRevision: Int
    let sourceTitle: String
    private var chatTask: Task<Void, Never>?
    private var threadTask: Task<Void, Never>?
    private var savedPageTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var completionTask: Task<Void, Never>?
    private var observation: AnyCancellable?
    private var accessObservation: AnyCancellable?
    private var removedIDs = Set<MessageID>()
    private var resolvedSources: [MessageResponse] = []
    private var generation = 0
    private var isOpen = false
    private var didPrepare = false
    private var replacements: [String: String] = [:]
    private var confirmedPlaceholders: [String: String] = [:]
    private var onCompleted: (() -> Void)?
    private var isCompleting = false

    init(
        store: ChatStore, sources: [MessageResponse],
        loadSources: (@MainActor () async throws -> [MessageResponse])?, sourceTitle: String? = nil
    ) {
        self.store = store
        self.sources = sources.sorted { $0.id < $1.id }
        self.loadSources = loadSources
        accountID = store.currentUserProfile?.uid
        sessionRevision = store.sessionRevision
        let id = sources.first?.chatId
        self.sourceTitle =
            sourceTitle
            ?? (store.state.chats.first(where: { $0.id == id })
            ?? store.state.archivedChats.first(where: { $0.id == id }))?.chatDisplayName
            ?? AppLanguage.localized("Conversation")
    }

    var previewSources: [MessageResponse] {
        resolvedSources.isEmpty ? sources : resolvedSources
    }
    var messageCount: Int { resolvedSources.isEmpty ? sources.count : resolvedSources.count }

    var isLoading: Bool { chatsLoading || threadsLoading || isLoadingSavedPage }
    var chatsFailed: Bool { store.canFetchHistory && store.state.chatListRefreshFailed }
    var threadsFailed: Bool { store.canFetchHistory && store.state.threadListRefreshFailed }
    var moreAvailable: Bool {
        !store.state.savedListHasMore.isDisjoint(with: [.activeChats, .activeThreads])
    }

    var destinationIssue: String? {
        guard let selectedTarget else { return nil }
        switch selectedTarget {
        case .saved:
            return store.canFetchHistory
                ? nil : AppLanguage.localized("Saved Messages requires a connection.")
        case .conversation(let destination):
            if targetRejected {
                return AppLanguage.localized("Sending is not allowed in this conversation.")
            }
            if groupChatWriteRestricted(for: destination) {
                return AppLanguage.localized("Your user group cannot post in group chats.")
            }
            guard store.historyCache?.accessRevoked(destination.id.chatID) != true else {
                return AppLanguage.localized("This conversation is no longer available.")
            }
            guard !store.canFetchHistory else { return nil }
            switch store.currentSavedSendDecision(for: destination.id) {
            case true?: return nil
            case false?:
                return AppLanguage.localized("Sending is not allowed in this conversation.")
            case nil: return AppLanguage.localized("Connect to check whether you can send.")
            }
        }
    }

    func groupChatWriteRestricted(for destination: ConversationListItem) -> Bool {
        guard store.currentUserProfile?.groupChatWriteRestricted == true else { return false }
        if store.groupChatWriteRestricted(chatID: destination.id.chatID) { return true }
        switch destination {
        case .chat(let chat): return chat.kind == .group
        case .thread(let thread): return thread.chatKind == .group
        }
    }

    var submitBlocked: Bool {
        if submission != nil {
            return !current(generation) || didPrepare || isSubmitting || confirmation != nil
        }
        if selectionBlocked || destinationIssue != nil || previewMessage == nil { return true }
        if case .conversation = selectedTarget {
            return !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && store.outgoingQueue.storageState != .ready
        }
        return false
    }

    var targetChangeBlocked: Bool { selectionBlocked || submission != nil }
    var commentBlocked: Bool {
        guard case .conversation = selectedTarget else { return true }
        return targetChangeBlocked || previewMessage == nil || destinationIssue != nil
    }

    var sendFailureDescription: String? {
        switch failure {
        case .sendFailed, .networkError, .busy, .serviceUnavailable, .messageTooLarge:
            return failure?.localizedDescription
        default: return nil
        }
    }

    func restoreSelectedDestinationDecision() async {
        guard current(generation), !store.canFetchHistory,
            case .conversation(let destination)? = selectedTarget
        else { return }
        _ = await store.savedSendDecision(for: destination.id)
    }

    var selectionBlocked: Bool {
        !isOpen || didPrepare || isResolving || isSubmitting || confirmation != nil
            || failure == .stale || failure == .unavailable
            || (loadSources == nil && failure == .tooMany)
    }

    func targets(matching query: String) -> [ConversationListItem] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return
            (store.state.chats.map(ConversationListItem.chat)
            + store.state.threads.map(ConversationListItem.thread))
            .filter { target in
                guard !query.isEmpty else { return true }
                switch target {
                case .chat(let chat):
                    return chat.chatDisplayName.localizedStandardContains(query)
                case .thread(let thread):
                    return (thread.chatName + " " + (thread.threadRootMessage.message ?? ""))
                        .localizedStandardContains(query)
                }
            }
            .sorted {
                if $0.activityDate != $1.activityDate { return $0.activityDate > $1.activityDate }
                if $0.id.chatID != $1.id.chatID { return $0.id.chatID < $1.id.chatID }
                return ($0.id.threadID ?? "") < ($1.id.threadID ?? "")
            }
    }

    func start() {
        guard !isOpen, !didPrepare else { return }
        isOpen = true
        generation += 1
        guard current(generation) else {
            failure = .unavailable
            return
        }
        do { try validate(sources) } catch let error as Failure { failure = error } catch {
            failure = .unavailable
        }
        observation = store.conversationMessages.changes.sink { [weak self] change in
            self?.receive(change)
        }
        accessObservation = store.chatAccessInvalidations.sink { [weak self] chatID in
            guard let self, chatID == self.sources.first?.chatId else { return }
            self.invalidateSource()
        }
        retryChats()
        retryThreads()
    }

    func stop() {
        isOpen = false
        generation += 1
        chatTask?.cancel()
        threadTask?.cancel()
        savedPageTask?.cancel()
        selectionTask?.cancel()
        completionTask?.cancel()
        chatTask = nil
        threadTask = nil
        savedPageTask = nil
        chatsLoading = false
        threadsLoading = false
        isLoadingSavedPage = false
        selectionTask = nil
        isResolving = false
        isSubmitting = false
        observation = nil
        accessObservation = nil
        confirmation = nil
        completionTask = nil
        onCompleted = nil
        isCompleting = false
    }

    private func current(_ token: Int) -> Bool {
        isOpen && generation == token && accountID != nil
            && store.currentUserProfile?.uid == accountID
            && store.sessionRevision == sessionRevision && !Task.isCancelled
    }

    func retryChats() {
        guard isOpen, !chatsLoading else { return }
        chatsLoading = true
        let token = generation
        chatTask = Task { [weak self] in await self?.loadChats(token: token) }
    }

    func retryThreads() {
        guard isOpen, !threadsLoading else { return }
        threadsLoading = true
        let token = generation
        threadTask = Task { [weak self] in await self?.loadThreads(token: token) }
    }

    func loadMore() {
        guard !isLoadingSavedPage, moreAvailable, current(generation) else { return }
        isLoadingSavedPage = true
        let token = generation
        savedPageTask = Task { [weak self] in
            guard let self, current(token) else { return }
            await store.loadMoreSavedConversations(chats: true, threads: true, archived: false)
            if current(token) {
                savedPageTask = nil
                isLoadingSavedPage = false
            }
        }
    }

    private func loadChats(token: Int) async {
        defer {
            if current(token) {
                chatsLoading = false
                chatTask = nil
            }
        }
        guard current(token) else { return }
        if chatsFailed { await store.refreshActiveChats() } else { await store.loadActiveChats() }
    }

    private func loadThreads(token: Int) async {
        defer {
            if current(token) {
                threadsLoading = false
                threadTask = nil
            }
        }
        guard current(token) else { return }
        if threadsFailed {
            await store.refreshActiveThreads()
        } else {
            await store.loadActiveThreads()
        }
    }

    func choose(_ target: ForwardDestination) {
        guard !targetChangeBlocked else { return }
        if case .saved = target, !store.canFetchHistory { return }
        if case .conversation(let destination) = target,
            groupChatWriteRestricted(for: destination)
        {
            failure = .groupChatWriteRestricted
            return
        }
        isResolving = true
        let token = generation
        selectionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.current(token) {
                    self.isResolving = false
                    self.selectionTask = nil
                }
            }
            do {
                let selection = try await self.resolveSources(token: token)
                if case .conversation(let destination) = target, !self.store.canFetchHistory {
                    _ = await self.store.savedSendDecision(for: destination.id)
                }
                guard self.current(token), self.failure != .stale else { return }
                if case .conversation(let destination) = target,
                    self.groupChatWriteRestricted(for: destination)
                {
                    throw Failure.groupChatWriteRestricted
                }
                try self.validate(selection)
                self.resolvedSources = selection.sorted { $0.id < $1.id }
                self.failure = nil
                self.selectedTarget = target
                self.targetRejected = false
                self.replacements = self.localReplacements(selection, target: target)
                self.requestConfirmationOrPreview()
            } catch {
                guard self.current(token), self.failure != .stale else { return }
                self.failure = error as? Failure ?? .loadFailed
            }
        }
    }

    func changeDestination() {
        guard !targetChangeBlocked else { return }
        selectedTarget = nil
        lengthPrompt = nil
        confirmation = nil
        previewMessage = nil
        previewRecords = []
        replacements = [:]
        confirmedPlaceholders = [:]
        targetRejected = false
        if failure != .stale { failure = nil }
    }

    func send(onCompleted: @escaping () -> Void) {
        guard !submitBlocked, lengthPrompt == nil else { return }
        // The comment is sent separately after the forward succeeds. Validate it
        // before either operation, except when retrying an already frozen pair.
        if submission == nil, case .conversation = selectedTarget,
            let prompt = MessageTextPolicy.Prompt(text: comment)
        {
            lengthPrompt = prompt
            return
        }
        submitValidated(onCompleted: onCompleted)
    }

    func confirmLength(_ prompt: MessageTextPolicy.Prompt, onCompleted: @escaping () -> Void) {
        guard !prompt.oversized, comment == prompt.wireText, case .conversation = selectedTarget
        else { return }
        lengthPrompt = nil
        submitValidated(onCompleted: onCompleted)
    }

    private func submitValidated(onCompleted: @escaping () -> Void) {
        guard !submitBlocked, let target = selectedTarget else { return }
        self.onCompleted = onCompleted
        failure = nil
        if submission?.confirmed == true {
            confirmSubmission()
            return
        }
        let previous = submission != nil
        if case .conversation(let destination) = target, submission == nil,
            let first = previewSources.first
        {
            submission = Submission(
                params: SendForwardParams(
                    clientGeneratedId: UUID().uuidString, chatId: destination.id.chatID,
                    threadId: destination.id.threadID, sourceChatId: first.chatId,
                    messageIds: previewSources.map(\.id),
                    confirmedPlaceholders: confirmedPlaceholders),
                comment: comment.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let token = generation
        isSubmitting = true
        selectionTask = Task { [weak self] in
            guard let self else { return }
            await submit(target, retrying: previous, token: token)
            if current(token) { selectionTask = nil }
        }
    }

    func cancelConfirmation() {
        guard confirmation != nil else { return }
        confirmation = nil
        changeDestination()
    }

    /// Consent changes the preview; sending always requires a separate Send activation.
    func confirm(_ value: Confirmation) {
        guard current(generation), !isSubmitting, !didPrepare, failure != .stale,
            confirmation?.id == value.id
        else { return }
        confirmedPlaceholders = value.replacements
        confirmation = nil
        rebuildPreview()
    }

    private func localReplacements(
        _ selection: [MessageResponse], target: ForwardDestination
    ) -> [String: String] {
        guard case .conversation = target else { return [:] }
        return Dictionary(
            uniqueKeysWithValues: selection.compactMap { source in
                let reason =
                    source.audioPending == true
                    ? "pendingAudio"
                    : store.outgoingQueue.forwardPlaceholderReason(
                        for: source, merging: selection.count > 1)
                return reason.map { (source.id.description, $0) }
            })
    }

    private func requestConfirmationOrPreview() {
        guard let selectedTarget else { return }
        let pending = replacements.filter { confirmedPlaceholders[$0.key] != $0.value }
        if !pending.isEmpty {
            previewMessage = nil
            previewRecords = []
            confirmation = Confirmation(
                target: selectedTarget, sources: previewSources, replacements: replacements,
                pendingReplacements: pending)
        } else {
            rebuildPreview()
        }
    }

    private func rebuildPreview() {
        guard selectedTarget != nil, let profile = store.currentUserProfile,
            !previewSources.isEmpty, failure != .stale, failure != .unavailable
        else {
            previewMessage = nil
            previewRecords = []
            return
        }
        let single = previewSources.count == 1
        var records = previewSources.map { sanitized($0, single: single) }
        if !single {
            let byID = Dictionary(
                uniqueKeysWithValues: records.map { ($0.id, $0.compactForwardPreview) })
            records = records.map { record in
                guard let quote = record.replyToMessage else { return record }
                return copy(record, reply: byID[quote.id] ?? sanitizedQuote(quote))
            }
        }
        previewRecords = single ? [] : records
        previewMessage =
            PendingOutgoingMessage(
                chatID: previewSources[0].chatId,
                clientGeneratedID: "forward-preview",
                body: .init(messageType: .text, clientGeneratedId: "forward-preview"),
                enqueuedAt: Date(), senderID: profile.uid,
                sender: User(
                    uid: profile.uid, gender: profile.gender, name: profile.username,
                    avatarUrl: profile.avatarUrl, userGroup: profile.userGroup),
                phase: .queued(blockedBy: nil),
                forwardRequest: .init(
                    sourceChatID: previewSources[0].chatId, sources: records,
                    allowPlaceholders: !confirmedPlaceholders.isEmpty)
            ).optimisticMessage
    }

    private func sanitized(_ source: MessageResponse, single: Bool) -> MessageResponse {
        let source =
            replacements[source.id.description].map {
                ForwardPlaceholderProjection.replacing(source, reason: $0)
            } ?? source
        let links =
            source.metadata?.linkPreviews.filter {
                $0.status == .ready || $0.status == .disabled
            } ?? []
        let everyone = source.metadata?.mentionsEveryone == true
        let origin =
            single
            ? source.forwardedFrom.map {
                ForwardedFromInfo(
                    sender: $0.sender, originalChatId: $0.originalChatId,
                    originalMessageId: $0.originalMessageId,
                    originalReplyTo: $0.originalReplyTo.map(sanitizedQuote))
            } : nil
        return MessageResponse(
            id: source.id, chatId: source.chatId, clientGeneratedId: source.clientGeneratedId,
            messageType: source.messageType, sender: source.sender, createdAt: source.createdAt,
            isDeleted: source.isDeleted, hasAttachments: source.hasAttachments,
            attachments: source.attachments, mentions: source.mentions, message: source.message,
            replyToMessage: source.replyToMessage.map(sanitizedQuote), sticker: source.sticker,
            forwardedFrom: origin, forwardedBundleId: source.forwardedBundleId,
            forwardedPreview: source.forwardedPreview,
            metadata: links.isEmpty && !everyone
                ? nil : .init(linkPreviews: links, mentionsEveryone: everyone),
            forwardedThreadReplyCount: source.forwardedThreadReplyCount
                ?? source.threadInfo?.replyCount)
    }

    private func sanitizedQuote(_ quote: MessagePreview) -> MessagePreview {
        guard quote.messageType == .invite else { return quote }
        return MessagePreview(
            id: quote.id, clientGeneratedId: quote.clientGeneratedId, createdAt: quote.createdAt,
            sender: quote.sender, messageType: .placeholder, isDeleted: quote.isDeleted,
            message: quote.isDeleted ? nil : "groupInvite")
    }

    private func copy(_ source: MessageResponse, reply: MessagePreview?) -> MessageResponse {
        MessageResponse(
            id: source.id, chatId: source.chatId, clientGeneratedId: source.clientGeneratedId,
            messageType: source.messageType, sender: source.sender, createdAt: source.createdAt,
            isDeleted: source.isDeleted, hasAttachments: source.hasAttachments,
            attachments: source.attachments, mentions: source.mentions, message: source.message,
            replyToMessage: reply, sticker: source.sticker, forwardedFrom: source.forwardedFrom,
            forwardedBundleId: source.forwardedBundleId, forwardedPreview: source.forwardedPreview,
            metadata: source.metadata, forwardedThreadReplyCount: source.forwardedThreadReplyCount)
    }

    private func resolveSources(token: Int) async throws -> [MessageResponse] {
        if let loadSources {
            do {
                let loaded = try await loadSources()
                guard current(token) else { throw CancellationError() }
                try validate(loaded)
                return loaded
            } catch let error as ForwardDestinationPicker.SourceError {
                guard current(token) else { throw CancellationError() }
                switch error {
                case .tooMany: throw Failure.tooMany
                case .unavailable:
                    throw store.canFetchHistory
                        ? Failure.topicUnavailable : Failure.threadNotDownloaded
                }
            }
        }
        try validate(sources)
        return sources
    }

    private func validate(_ selection: [MessageResponse]) throws {
        guard !selection.isEmpty else {
            throw loadSources == nil ? Failure.unavailable : Failure.topicUnavailable
        }
        guard selection.count <= 100 else { throw Failure.tooMany }
        guard let chatID = sources.first?.chatId, !chatID.isEmpty,
            Set(selection.map(\.id)).count == selection.count,
            selection.allSatisfy({ $0.chatId == chatID })
        else { throw Failure.unavailable }
        guard store.historyCache?.accessRevoked(chatID) != true else { throw Failure.stale }
        guard !selection.contains(where: { $0.isDeleted || removedIDs.contains($0.id) }) else {
            throw Failure.stale
        }
        guard selection.allSatisfy({ $0.messageType != .system && $0.messageType != .invite })
        else {
            throw loadSources == nil ? Failure.unavailable : Failure.topicUnavailable
        }
    }

    private func submit(_ target: ForwardDestination, retrying: Bool, token: Int) async {
        guard current(token), !didPrepare else { return }
        defer { if current(token), !isCompleting { isSubmitting = false } }
        var attempted = false
        do {
            switch target {
            case .saved:
                try validate(previewSources)
                for message in previewSources {
                    guard current(token), store.canFetchHistory else { throw Failure.sendFailed }
                    try validate(previewSources)
                    try await store.savedMessages.save(message)
                }
                guard current(token) else { return }
                didPrepare = true
                onCompleted?()
            case .conversation(let destination):
                guard let submission else { return }
                if !retrying {
                    try validate(previewSources)
                    guard !groupChatWriteRestricted(for: destination) else {
                        throw Failure.groupChatWriteRestricted
                    }
                    try await store.prepareForwardDestination(destination.id)
                    guard current(token) else { return }
                    try validate(previewSources)
                }
                guard current(token) else { return }
                attempted = true
                _ = try await store.sendForward(submission.params)
                guard current(token), self.submission?.params == submission.params else { return }
                confirmSubmission()
            }
        } catch {
            guard current(token), !didPrepare, submission?.confirmed != true else { return }
            if case .saved = target {
                failure = error as? Failure ?? .sendFailed
                return
            }
            handleSendFailure(error, retrying: retrying, attempted: attempted)
        }
    }

    private func handleSendFailure(_ error: Error, retrying: Bool, attempted: Bool) {
        let api = error as? APIError
        var status: Int?
        var required: [String: String]?
        if case .http(let code, let data) = api {
            status = code
            if code == 400,
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let byID = object["forwardPlaceholdersById"] as? [String: String]
            {
                let ids = Set(previewSources.map { $0.id.description })
                required = byID.filter {
                    ids.contains($0.key) && ["pendingAudio", "nestedForward"].contains($0.value)
                }
            }
        }
        let needsConsent = required?.contains { confirmedPlaceholders[$0.key] != $0.value } == true
        let rejected = status == 403 || status == 404
        let gone = status == 410
        let uncertain: Bool
        switch api {
        case .transport, .unavailable, .unexpectedResponse, .decoding: uncertain = true
        case .http(let code, _): uncertain = code >= 500
        case nil: uncertain = !(error is SpeakingWriteError) && !(error is Failure)
        default: uncertain = false
        }
        if !attempted || gone || status == 409 || rejected || needsConsent
            || (!retrying && !uncertain)
        {
            submission = nil
        }
        if needsConsent, let required {
            failure = nil
            replacements = required
            requestConfirmationOrPreview()
        } else if api?.isMessageTooLarge == true {
            submission = nil
            failure = .messageTooLarge
        } else if gone {
            failure = .stale
            previewMessage = nil
            previewRecords = []
        } else if api?.isGroupChatWriteRestricted == true {
            targetRejected = true
            failure = .groupChatWriteRestricted
        } else if case .groupChatWriteRestricted? = error as? SpeakingWriteError {
            failure = .groupChatWriteRestricted
        } else if let mode = api?.speakingRestriction
            ?? (error as? SpeakingWriteError)?.speakingRestriction
        {
            targetRejected = rejected
            failure = .restricted(mode)
        } else if rejected {
            targetRejected = true
            failure = .sendFailed
        } else {
            switch api {
            case .transport: failure = .networkError
            case .unavailable: failure = .serviceUnavailable
            case .http(let code, _) where code == 429: failure = .busy
            case .http(let code, _) where code >= 500: failure = .serviceUnavailable
            default: failure = error as? Failure ?? .sendFailed
            }
            if failure == .stale || failure == .unavailable {
                previewMessage = nil
                previewRecords = []
            }
        }
    }

    /// RPC replies and matching realtime delivery race; only one may append the comment.
    private func confirmSubmission() {
        guard current(generation), !didPrepare, !isCompleting, var submission else { return }
        submission.confirmed = true
        self.submission = submission
        isCompleting = true
        isSubmitting = true
        failure = nil
        let token = generation
        completionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if current(token) {
                    isCompleting = false
                    isSubmitting = false
                    completionTask = nil
                }
            }
            do {
                if !submission.comment.isEmpty, store.outgoingQueue.storageState != .ready {
                    await store.retryLocalStorage()
                    guard current(token) else { return }
                }
                if !submission.comment.isEmpty {
                    try await store.outgoingQueue.enqueueIndependentText(
                        chatID: submission.params.chatId, threadID: submission.params.threadId,
                        text: submission.comment)
                }
                guard current(token), !didPrepare else { return }
                didPrepare = true
                self.submission = nil
                onCompleted?()
            } catch {
                guard current(token) else { return }
                failure = .sendFailed
            }
        }
    }

    private func receive(_ change: ConversationChange) {
        guard isOpen else { return }
        let deleted: [MessageID]
        let chatID: String
        switch change {
        case .reset:
            stop()
            return
        case .syncHistoryInvalidated(let chatID, let purge):
            if purge, chatID == sources.first?.chatId { invalidateSource() }
            return
        case .realtime(.message(let message)), .realtime(.messageUpdated(let message)):
            if let submission,
                message.clientGeneratedId == submission.params.clientGeneratedId,
                message.sender.uid == accountID, message.chatId == submission.params.chatId,
                message.replyRootId == submission.params.threadId
            {
                confirmSubmission()
            }
            return
        case .realtime(.messageDeleted(let message)):
            chatID = message.chatId
            deleted = [message.id]
        case .realtime(.messagesBulkDeleted(let payload)):
            chatID = payload.chatId
            deleted = payload.messageIds
        default:
            return
        }
        guard chatID == sources.first?.chatId else { return }
        removedIDs.formUnion(deleted)
        let watched = confirmation?.sources ?? (resolvedSources.isEmpty ? sources : resolvedSources)
        if watched.contains(where: { removedIDs.contains($0.id) }) {
            invalidateSource()
        }
    }

    private func invalidateSource() {
        confirmation = nil
        previewMessage = nil
        previewRecords = []
        // An uncertain mutation can still have committed; only a receipt or
        // a definitive server rejection resolves its frozen operation.
        guard submission == nil else { return }
        failure = .stale
        selectionTask?.cancel()
        selectionTask = nil
        isResolving = false
        isSubmitting = false
    }
}
