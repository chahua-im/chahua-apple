import ChahuaAPI
import SwiftUI

/// The destination picker and confirmation preview share one sheet and never navigate a chat.
struct ForwardPickerContent: View {
    @Environment(\.conversationDisplayValues) private var display
    @ObservedObject var store: ChatStore
    @ObservedObject var model: ForwardDestinationPickerModel
    @Binding var query: String
    let onClose: () -> Void
    let onCompleted: () -> Void
    var onContentHeightChange: (Bool, CGFloat) -> Void = { _, _ in }

    @Environment(\.colorScheme) private var colorScheme
    @State private var showsRecentMessages = false
    @StateObject private var commentInput = ComposerInputState()
    @FocusState private var commentFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pickerHeaderHeight: CGFloat = 0
    @State private var previewHeaderHeight: CGFloat = 0
    @State private var pickerRowsHeight: CGFloat = 0
    @State private var searchHeight: CGFloat = 0
    @State private var previewHeight: CGFloat = 0
    @State private var previewWidth: CGFloat = 0
    @State private var footerHeight: CGFloat = 0

    // The Mac artwork uses 32-point avatars and denser rows; touch layouts
    // retain 40-point avatars and larger vertical spacing in the same views.
    private var avatarDiameter: CGFloat {
        #if os(macOS)
            32
        #else
            40
        #endif
    }

    private var rowVerticalPadding: CGFloat {
        #if os(macOS)
            8
        #else
            12
        #endif
    }

    private var measuredHeight: CGFloat {
        if model.selectedTarget == nil {
            guard pickerHeaderHeight > 0, searchHeight > 0, pickerRowsHeight > 0 else { return 0 }
            return pickerHeaderHeight + searchHeight + 12 + pickerRowsHeight
        }
        guard previewHeaderHeight > 0, previewHeight > 0, footerHeight > 0 else { return 0 }
        return previewHeaderHeight + previewHeight + footerHeight
    }

    var body: some View {
        pages
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onChange(of: measuredHeight) { _, height in
                guard height > 0 else { return }
                onContentHeightChange(model.selectedTarget != nil, ceil(height))
            }
            .onChange(of: model.selectedTarget != nil) { _, isPreview in
                if !isPreview {
                    previewHeight = 0
                    onContentHeightChange(true, 0)
                }
                onContentHeightChange(isPreview, ceil(measuredHeight))
            }
            .sheet(isPresented: $showsRecentMessages) {
                if case .conversation(let destination)? = model.selectedTarget {
                    ForwardRecentMessagesView(store: store, destination: destination)
                }
            }
    }

    @ViewBuilder
    private var pages: some View {
        #if os(macOS)
            // Both pages slide inside the same clipped sheet while AppKit
            // resizes the window. The picker exits toward the leading edge.
            ZStack(alignment: .top) {
                if let target = model.selectedTarget {
                    previewPage(target)
                        .transition(reduceMotion ? .identity : .move(edge: .trailing))
                } else {
                    pickerPage
                        .transition(reduceMotion ? .identity : .move(edge: .leading))
                }
            }
            .clipped()
            .animation(
                reduceMotion ? nil : .easeInOut(duration: ForwardSheetLayout.transitionDuration),
                value: model.selectedTarget != nil)
        #else
            NavigationStack {
                pickerPage
                    .navigationDestination(
                        isPresented: Binding(
                            get: { model.selectedTarget != nil },
                            set: { if !$0 { model.changeDestination() } })
                    ) {
                        previewPage(model.selectedTarget)
                            .navigationBarBackButtonHidden(true)
                            .toolbar(.hidden, for: .navigationBar)
                    }
                    .toolbar(.hidden, for: .navigationBar)
            }
        #endif
    }

    private var pickerPage: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header(isPreview: false)
                status
            }
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                pickerHeaderHeight = $0
            }
            picker
        }
        .background(cardBackground)
    }

    private func previewPage(_ target: ForwardDestination?) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header(isPreview: true)
                status
                if target != nil {
                    Text("From \(model.sourceTitle)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 9)
                }
            }
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                previewHeaderHeight = $0
            }
            .layoutPriority(1)
            if let target {
                preview
                VStack(spacing: 12) {
                    destinationSection(target)
                    footer(target)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    footerHeight = $0
                }
                .layoutPriority(1)
            }
        }
        .background(cardBackground)
    }

    // Sizes in points. The forwarding mockups are exported at 2×.
    #if os(macOS)
        private let sendButtonDiameter: CGFloat = 26
        private let sendHitDiameter: CGFloat = 26
        private let composerInset: CGFloat = 3
    #else
        private let sendButtonDiameter: CGFloat = 40
        private let sendHitDiameter: CGFloat = 44
        private let composerInset: CGFloat = 1
    #endif

    private func header(isPreview: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if !isPreview {
                closeButton
            } else {
                CircularHeaderButton(
                    systemImage: "chevron.backward", action: model.changeDestination
                )
                .disabled(model.targetChangeBlocked)
                .accessibilityLabel("Back to destinations")
                .accessibilityIdentifier("forward-preview-back")
            }
            VStack(alignment: .leading, spacing: 3) {
                if !isPreview {
                    Text("Forward to…")
                        .font(.headline)
                    if model.messageCount == 1 {
                        Text("1 message from \(model.sourceTitle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(model.messageCount) messages from \(model.sourceTitle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if model.messageCount == 1 {
                    Text("Forward message")
                        .font(.headline)
                } else {
                    Text("Forward \(model.messageCount) messages")
                        .font(.headline)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(
                maxWidth: .infinity, minHeight: CircularHeaderIcon.diameter,
                alignment: isPreview ? .center : .leading
            )
            .multilineTextAlignment(isPreview ? .center : .leading)
            .accessibilityAddTraits(.isHeader)
            if isPreview {
                closeButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, rowVerticalPadding + 4)
    }

    private var closeButton: some View {
        CircularHeaderButton(systemImage: "xmark", role: .cancel, action: onClose)
            .disabled(model.isSubmitting)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close forwarding")
            .accessibilityIdentifier("forward-close")
    }

    @ViewBuilder
    private var status: some View {
        if let message =
            (model.sendFailureDescription == nil ? model.failure?.localizedDescription : nil)
            ?? model.destinationIssue
        {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(ChahuaTheme.destructive)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .accessibilityIdentifier("forward-selection-error")
        }
        if model.isResolving {
            ProgressView("Preparing preview…")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
    }

    private var picker: some View {
        VStack(spacing: 12) {
            searchField
                .padding(.horizontal, 16)
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    searchHeight = $0
                }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        model.choose(.saved)
                    } label: {
                        HStack(spacing: 12) {
                            savedAvatar
                            Text("Saved Messages")
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, rowVerticalPadding)
                        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(ChahuaTheme.separator.opacity(0.5))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.selectionBlocked || !store.canFetchHistory)
                    .accessibilityIdentifier("forward-destination-saved")

                    Text("Recent")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 4)
                    recentDestinations
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    pickerRowsHeight = $0
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search chats and threads", text: $query)
                .textFieldStyle(.plain)
                .accessibilityIdentifier("forward-destination-search")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(10)
        .background(ChahuaTheme.secondaryBackground, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var recentDestinations: some View {
        let targets = model.targets(matching: query)
        VStack(spacing: 0) {
            ForEach(targets) { target in
                Button {
                    model.choose(.conversation(target))
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            conversationIdentity(target)
                            if model.groupChatWriteRestricted(for: target) {
                                Text("Your user group cannot post in group chats.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        destinationChevron
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, rowVerticalPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.selectionBlocked || model.groupChatWriteRestricted(for: target))
                if target.id != targets.last?.id {
                    Divider().padding(.leading, 64)
                }
            }
        }
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(ChahuaTheme.separator.opacity(0.5))
        }

        if model.isLoading {
            ProgressView("Loading conversations…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        } else if targets.isEmpty && !model.chatsFailed && !model.threadsFailed {
            Text(
                query.isEmpty
                    ? "No recent conversations" : "No matching conversations in loaded results"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)
        }
        if model.chatsFailed {
            retryRow("Could not load chats", action: model.retryChats)
        }
        if model.threadsFailed {
            retryRow("Could not load threads", action: model.retryThreads)
        }
        // Search filters loaded pages only; paging remains available even without matches.
        if model.moreAvailable {
            Button("Load More", action: model.loadMore)
                .frame(maxWidth: .infinity, minHeight: 36)
                .disabled(model.isLoadingSavedPage)
        }
    }

    private var preview: some View {
        ScrollView {
            if previewWidth > 1 {
                Group {
                    if let message = model.previewMessage {
                        ForwardMessagePreview(
                            store: store, message: message, records: model.previewRecords,
                            width: previewWidth
                        )
                        .allowsHitTesting(!model.isSubmitting)
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 64)
                            .opacity(model.confirmation == nil ? 0 : 1)
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    previewHeight = $0
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: previewHeight > 0 ? previewHeight : nil)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            previewWidth = max(0, $0 - 8)
        }
        .background(ChahuaTheme.conversationBackground(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(ChahuaTheme.separator.opacity(0.5))
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 16)
    }

    private func destinationSection(_ target: ForwardDestination) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Forward to")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fontWeight(.semibold)
            HStack(spacing: 12) {
                switch target {
                case .saved:
                    savedAvatar
                    Text("Saved Messages")
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .conversation(let conversation):
                    HStack(spacing: 12) {
                        ConversationAvatarView(
                            item: conversation, store: store, diameter: avatarDiameter)
                        Text(verbatim: target.title)
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if case .conversation = target {
                    Button {
                        showsRecentMessages = true
                    } label: {
                        Image(systemName: "ellipsis.message")
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ChahuaTheme.accent)
                    .accessibilityLabel("View recent messages")
                    .disabled(model.isSubmitting)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, rowVerticalPadding)
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(ChahuaTheme.separator.opacity(0.5))
            }
        }
    }

    private func footer(_ target: ForwardDestination) -> some View {
        let groupID = mainGroupDestinationID(target)
        let canMentionEveryone =
            groupID.map { store.canMentionEveryone(chatID: $0, threadID: nil) } == true
        let everyoneName = canMentionEveryone ? MessageMentions.everyoneName : nil
        return VStack(alignment: .leading, spacing: 0) {
            if case .conversation(let destination) = target,
                let search = memberSearch(for: destination)
            {
                ComposerMentionSuggestions(
                    input: commentInput, isEnabled: !model.commentBlocked,
                    canMentionEveryone: canMentionEveryone,
                    accountID: store.currentUserProfile?.uid,
                    search: { @MainActor @Sendable query in try await search(query) }
                )
                .id(destination.id)
            }
            if model.isSubmitting {
                ProgressView("Forwarding…")
                    .padding(.bottom, 12)
            } else if let message = model.sendFailureDescription {
                HStack {
                    Text(verbatim: message)
                        .font(.callout)
                        .foregroundStyle(ChahuaTheme.destructive)
                    Spacer()
                    Button("Retry") { submit() }
                        .disabled(model.submitBlocked)
                }
                .padding(.bottom, 12)
            }
            if case .conversation = target {
                HStack(alignment: .bottom, spacing: 8) {
                    commentEditor
                        .onChange(of: model.comment, initial: true) { _, comment in
                            commentInput.receiveExternalText(comment, everyoneName: everyoneName)
                        }
                        .onChange(of: everyoneName) { _, name in
                            commentInput.receiveExternalText(model.comment, everyoneName: name)
                        }
                        .padding(.leading, 12)
                        .padding(.vertical, 4)
                        .frame(minHeight: sendHitDiameter)
                    Button(action: submit) {
                        Image(systemName: "paperplane.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: sendButtonDiameter, height: sendButtonDiameter)
                            .background(ChahuaTheme.accent, in: Circle())
                            .frame(width: sendHitDiameter, height: sendHitDiameter)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.submitBlocked)
                    .accessibilityLabel("Forward")
                    .accessibilityIdentifier("forward-send")
                }
                .padding(composerInset)
                .background(cardBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(ChahuaTheme.separator.opacity(0.5)))
            } else {
                Button("Forward to \(target.title)", action: submit)
                    .buttonStyle(.borderedProminent)
                    .tint(ChahuaTheme.accent)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .disabled(model.submitBlocked)
                    .accessibilityIdentifier("forward-send")
            }
        }
        .task(id: groupID.map { store.sendPermissionStamp(for: .init(chatID: $0)) }) {
            if let groupID, store.canFetchHistory, !store.hasCurrentGroupWriteInfo(chatID: groupID)
            {
                _ = try? await store.groupInfo(chatID: groupID)
            }
        }
    }

    private func submit() {
        if case .conversation? = model.selectedTarget,
            !commentInput.prepareExplicitSubmission(allowEmptyUnfocused: true)
        {
            return
        }
        model.send(onCompleted: onCompleted)
    }

    private func keyboardSubmit() {
        guard !commentInput.isComposing else { return }
        if commentInput.onMentionKey?(.accept) == true { return }
        guard commentInput.prepareSubmission(allowEmptyUnfocused: true) else { return }
        model.send(onCompleted: onCompleted)
    }

    @ViewBuilder
    private var commentEditor: some View {
        // Reuse the composer's native input tracking: SwiftUI does not expose
        // marked text, which must hide the placeholder during IME composition.
        #if os(macOS)
            ComposerTextInput(
                input: commentInput, draft: $model.comment, isEnabled: !model.commentBlocked,
                onCompositionChanged: nil, onSubmit: keyboardSubmit, maximumHeight: 84,
                accessibilityLabel: AppLanguage.localized("Add a comment (optional)")
            )
            .overlay(alignment: .topLeading) {
                if !commentInput.isComposing && (commentInput.editorText ?? model.comment).isEmpty {
                    Text("Add a comment (optional)")
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        #else
            TextField(
                "Add a comment (optional)",
                text: Binding(
                    get: { commentInput.editorText ?? model.comment },
                    set: { commentInput.receiveEditorText($0) }),
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .lineLimit(1...3)
            .disabled(model.commentBlocked)
            .focused($commentFocused)
            .onSubmit(keyboardSubmit)
            .onKeyPress(keys: [.return]) { press in
                guard press.modifiers.isEmpty, !commentInput.isComposing,
                    case .committed = commentInput.nativeInput?.snapshot()
                else { return .ignored }
                keyboardSubmit()
                return .handled
            }
            .onKeyPress(keys: [.tab]) { press in
                guard press.modifiers.isEmpty else { return .ignored }
                return commentMentionKey(.accept)
            }
            .onKeyPress(.upArrow) { commentMentionKey(.up) }
            .onKeyPress(.downArrow) { commentMentionKey(.down) }
            .onKeyPress(.escape) { commentMentionKey(.dismiss) }
            .background {
                ComposerInputBridge(
                    input: commentInput, draft: $model.comment, isFocused: commentFocused,
                    isEnabled: !model.commentBlocked, onCompositionChanged: nil,
                    onSubmit: keyboardSubmit
                )
                .accessibilityHidden(true)
            }
        #endif
    }

    private func commentMentionKey(_ key: ComposerMentionKey) -> KeyPress.Result {
        guard !commentInput.isComposing else { return .ignored }
        return commentInput.onMentionKey?(key) == true ? .handled : .ignored
    }

    private func mainGroupDestinationID(_ target: ForwardDestination) -> String? {
        guard case .conversation(.chat(let chat)) = target, chat.kind == .group else { return nil }
        return chat.id
    }

    private func memberSearch(for destination: ConversationListItem) -> ComposerMemberSearch? {
        let isGroup: Bool
        switch destination {
        case .chat(let chat): isGroup = chat.kind == .group
        case .thread(let thread): isGroup = thread.chatKind == .group
        }
        guard isGroup else { return nil }
        return { @MainActor @Sendable [store, chatID = destination.id.chatID] query in
            try await store.groupMembers(chatID: chatID, query: query).members
        }
    }

    private func conversationIdentity(_ target: ConversationListItem) -> some View {
        HStack(spacing: 12) {
            ConversationAvatarView(item: target, store: store, diameter: avatarDiameter)
            VStack(alignment: .leading, spacing: 4) {
                switch target {
                case .chat(let chat):
                    Text(chat.chatDisplayName)
                        .font(.headline)
                        .lineLimit(2)
                    ChatPresenceContent(presence: store.presence) { presence in
                        if let subtitle = ChatPresenceDisplay.subtitle(for: chat, in: presence) {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if chat.kind == .group, let preview = chat.lastMessage,
                            display.hidesGroupPreview(preview)
                        {
                            Text("[Blocked message]").foregroundStyle(.secondary)
                        } else if let preview = chat.lastMessage {
                            MessageSummaryText(preview, fontSize: 13, color: .secondary)
                        } else {
                            Text(chat.kind == .dm ? LocalizedStringKey("Direct message") : "Group")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                case .thread(let thread):
                    if thread.chatKind == .group,
                        display.hidesGroupPreview(thread.threadRootMessage)
                    {
                        Text("[Blocked message]")
                    } else {
                        MessageSummaryText(
                            thread.threadRootMessage, fontSize: 15, weight: .semibold,
                            lineLimit: 2, fallback: AppLanguage.localized("Message"))
                    }
                    Label(
                        "\(thread.chatName) · \(thread.replyCount) replies",
                        systemImage: "text.bubble"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var savedAvatar: some View {
        Image(systemName: "bookmark.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: avatarDiameter, height: avatarDiameter)
            .background(ChahuaTheme.accent, in: Circle())
            .accessibilityHidden(true)
    }

    private var destinationChevron: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private var cardBackground: Color {
        ChahuaTheme.ChatBubble.incomingBackground(for: colorScheme)
    }

    private func retryRow(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Button("Retry", action: action)
        }
        .padding(.vertical, 8)
    }
}
