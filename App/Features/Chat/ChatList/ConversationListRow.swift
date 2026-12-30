import ChahuaAPI
import SwiftUI

struct ConversationListRow: View, Equatable {
    let item: ConversationListItem
    let draft: String
    private let draftMentionNames: [Int32: String]
    var pending: LocalOutgoingMessage? = nil
    // Presence and receipt changes are observed by their small child views.
    let store: ChatStore
    let currentUserID: Int32
    let isSelected: Bool
    var badgeColor = ConversationListPreferences.defaultUnreadBadgeColor
    private let isMuted: Bool
    private let usesMutedBadges: Bool
    private let currentUserName: String?
    private let canMentionEveryone: Bool
    private let localization: ConversationListSwipeActionCache.Actions?
    @Environment(\.conversationDisplayValues) private var display
    @Environment(\.isWideChatLayout) private var isWideChatLayout
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    // Row creation and minute ticks must not rebuild Foundation's formatter.
    // View rendering serializes access on the main actor, including locale changes.
    @MainActor private static let relativeTimeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .numeric
        return formatter
    }()

    init(
        item: ConversationListItem, draft: String, pending: LocalOutgoingMessage? = nil,
        store: ChatStore, currentUserID: Int32, isSelected: Bool,
        badgeColor: ConversationUnreadBadgeColor = ConversationListPreferences
            .defaultUnreadBadgeColor,
        localization: ConversationListSwipeActionCache.Actions? = nil
    ) {
        self.item = item
        self.draft = draft
        draftMentionNames =
            draft.isEmpty
            ? [:]
            : store.drafts.draftMentionNames(
                chatID: item.id.chatID, threadID: item.id.threadID)
        self.pending = pending
        self.store = store
        self.currentUserID = currentUserID
        self.isSelected = isSelected
        self.badgeColor = badgeColor
        self.localization = localization
        let now = Date.now
        if case .chat(let chat) = item {
            isMuted = chat.notificationMuted(defaults: store.state.notificationDefaults, now: now)
        } else {
            isMuted = item.hasMutedBadges(defaults: store.state.notificationDefaults, now: now)
        }
        usesMutedBadges = item.hasMutedBadges(defaults: store.state.notificationDefaults, now: now)
        currentUserName = store.currentUserProfile?.username
        canMentionEveryone =
            (!draft.isEmpty || pending?.messageType == .text)
            && store.canMentionEveryone(chatID: item.id.chatID, threadID: item.id.threadID)
    }

    // Only the callback-free visual subtree is equatable. Selection/actions stay
    // outside this boundary so new closures and busy state are never discarded.
    // Snapshot the store-derived display values above: comparing a live store
    // reference cannot detect notification-default or sender-name changes.
    // The palette identity also invalidates eager strings when language modes
    // or system preferred languages change without a different Locale value.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.item == rhs.item && lhs.draft == rhs.draft
            && lhs.draftMentionNames == rhs.draftMentionNames
            && lhs.pending == rhs.pending && lhs.currentUserID == rhs.currentUserID
            && lhs.isSelected == rhs.isSelected && lhs.badgeColor == rhs.badgeColor
            && lhs.isMuted == rhs.isMuted && lhs.usesMutedBadges == rhs.usesMutedBadges
            && lhs.currentUserName == rhs.currentUserName
            && lhs.canMentionEveryone == rhs.canMentionEveryone
            && lhs.localization === rhs.localization
    }

    private var usesDesktopDensity: Bool {
        ConversationListMetrics.usesDesktopDensity(isWide: isWideChatLayout)
    }

    private var previewFontSize: CGFloat { usesDesktopDensity ? 13 : 17 }

    private var threadParentKind: ChatKind? {
        guard case .thread(let thread) = item else { return nil }
        return thread.chatKind
    }

    var body: some View {
        let pendingPreview = item.pendingPreview(pending)
        ConversationListRowContent(isWide: isWideChatLayout, isSelected: isSelected) { diameter in
            ConversationAvatarView(
                item: item, store: store, diameter: diameter, isSelected: isSelected)
        } title: {
            if case .thread(let thread) = item, thread.chatKind == .group,
                display.hidesGroupPreview(thread.threadRootMessage)
            {
                Text("[Blocked message]")
            } else if case .thread(let thread) = item {
                MessageSummaryText(
                    thread.threadRootMessage, fontSize: usesDesktopDensity ? 14 : 17,
                    color: isSelected ? .white : .primary, weight: .semibold,
                    fallback: AppLanguage.localized("Message"))
            } else {
                Text(item.title)
            }
        } titleAccessory: {
            HStack(spacing: 4) {
                ConversationListDeliveryIndicator(
                    item: item, hasDraft: !draft.isEmpty, pending: pendingPreview,
                    currentUserID: currentUserID, receipts: store.listReadReceipts)
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(activityLabel(now: context.date))
                        .font(usesDesktopDensity ? .system(size: 11) : .footnote)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                }
            }
            .foregroundStyle(
                isSelected
                    ? Color.white.opacity(usesDesktopDensity ? 0.88 : 0.8)
                    : (usesDesktopDensity ? Color.secondary : Color.primary)
            )
            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
        } subtitle: {
            if !draft.isEmpty {
                MessageSummaryText(
                    source: draft, fontSize: previewFontSize, color: subtitleColor,
                    prefix: AppLanguage.localized("Draft") + ": ",
                    mentionsEveryone: canMentionEveryone, mentionNames: draftMentionNames)
            } else if let pendingPreview {
                MessageSummaryText(
                    pending: pendingPreview, fontSize: previewFontSize,
                    color: subtitleColor,
                    prefix: item.isDirectMessage
                        ? ""
                        : (currentUserName
                            ?? AppLanguage.localized("User \(currentUserID)")) + ": ",
                    mentionsEveryone: canMentionEveryone)
            } else if !item.isDirectMessage, let preview = item.previewMessage,
                display.hidesGroupPreview(preview)
            {
                Text("[Blocked message]").foregroundStyle(subtitleColor)
            } else if let preview = item.previewMessage {
                MessageSummaryText(
                    preview, fontSize: previewFontSize, color: subtitleColor,
                    prefix: item.previewSenderName(parentKind: threadParentKind)
                        .map { $0 + ": " } ?? "",
                    boldPrefix: true, fallback: AppLanguage.localized("Message"))
            } else {
                Text("No messages yet")
                    .font(.system(size: previewFontSize))
                    .foregroundStyle(subtitleColor)
            }
        } subtitleAccessories: {
            let accent = usesMutedBadges ? nil : badgeColor
            if item.unreadMentions > 0 {
                ConversationListActivityBadge(accent: accent) {
                    Text("@")
                }
                .accessibilityLabel("Unread mentions and replies")
            }
            if item.unreadReactions > 0 {
                ConversationListActivityBadge(accent: accent) {
                    Image(systemName: "heart.fill")
                }
                .accessibilityLabel("Unread reactions")
            }
            if item.unreadCount > 0 {
                ConversationListActivityBadge(
                    isSingleCharacter: item.unreadCount < 10, accent: accent
                ) {
                    Text(item.unreadCount > 99 ? "99+" : String(item.unreadCount))
                }
                .accessibilityLabel("\(item.unreadCount) unread messages")
            } else if isMuted {
                Image(systemName: "bell.slash.fill")
                    .font(.footnote)
                    .foregroundStyle(isSelected ? Color.white.opacity(0.88) : Color.secondary)
                    .frame(minWidth: 24)
                    .accessibilityLabel("Muted")
            }
        }
    }

    private var subtitleColor: Color {
        isSelected ? Color.white.opacity(0.88) : .secondary
    }

    @MainActor private func activityLabel(now: Date) -> String {
        let date = max(item.activityDate, item.pendingPreview(pending)?.enqueuedAt ?? .distantPast)
        guard date != .distantPast else { return "" }
        if calendar.isDate(date, inSameDayAs: now) {
            let minutes = max(1, Int(now.timeIntervalSince(date) / 60))
            let formatter = Self.relativeTimeFormatter
            if formatter.locale != locale { formatter.locale = locale }
            return formatter.localizedString(
                from: minutes < 60
                    ? DateComponents(minute: -minutes) : DateComponents(hour: -(minutes / 60)))
        }
        let format = Date.FormatStyle(locale: locale, calendar: calendar).month(.abbreviated).day()
        return date.formatted(
            calendar.component(.year, from: date) == calendar.component(.year, from: now)
                ? format : format.year())
    }

}

/// A named, single-row view keeps ForEach's element construction cheap. Do not
/// make this boundary equatable: its callbacks, reveal binding and busy state
/// must always be refreshed, unlike the callback-free visual content below.
struct ConversationListSwipeRow: View {
    let row: ConversationListRow
    let selectionColor: Color
    let archived: Bool
    let pendingAction: ConversationListAction?
    let actions: ConversationListSwipeActionCache.Actions
    @Binding var revealedID: ConversationKey?
    let onSelect: () -> Void
    let onAction: (String) -> Void
    @Environment(\.isWideChatLayout) private var isWideChatLayout

    private var item: ConversationListItem { row.item }

    private var blocksInteraction: Bool {
        pendingAction != nil && pendingAction != .markRead && pendingAction != .markUnread
    }

    var body: some View {
        let leading = actions.leading(for: item)
        let trailing = actions.trailing(for: item, archived: archived)
        SwipeRow(
            id: item.id, revealedID: $revealedID,
            leadingAction: leading, trailingActions: trailing, isBusy: blocksInteraction,
            onAction: onAction
        ) {
            Button {
                guard revealedID == nil else {
                    revealedID = nil
                    return
                }
                guard !row.isSelected else { return }
                onSelect()
            } label: {
                row
                    .equatable()
                    .contentShape(Rectangle())
                    .overlay {
                        if blocksInteraction {
                            ProgressView()
                                .padding(10)
                                .background(
                                    .regularMaterial, in: RoundedRectangle(cornerRadius: 10)
                                )
                                .accessibilityLabel("Updating conversation")
                                .allowsHitTesting(false)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(row.isSelected ? .isSelected : [])
            .background(
                row.isSelected ? selectionColor : Color.clear,
                in: RoundedRectangle(cornerRadius: isWideChatLayout ? 10 : 0)
            )
            .accessibilityActions {
                if pendingAction == nil {
                    if let leading {
                        Button(leading.title) { onAction(leading.action) }
                    }
                    ForEach(trailing, id: \.symbol) { action in
                        Button(action.title) { onAction(action.action) }
                    }
                }
            }
        }
        .onChange(of: blocksInteraction) { _, blocksInteraction in
            if blocksInteraction, revealedID == item.id { revealedID = nil }
        }
        .onDisappear {
            if revealedID == item.id { revealedID = nil }
        }
    }
}

/// Cache only localized, invariant action values, not row eligibility or busy
/// state. Unread/read-through, chat/thread and archive choices stay live.
@MainActor
final class ConversationListSwipeActionCache {
    final class Actions {
        private let markRead: SwipeRowAction
        private let markUnread: SwipeRowAction
        private let activeChat: [SwipeRowAction]
        private let archivedChat: [SwipeRowAction]
        private let mutedThread: [SwipeRowAction]
        private let activeThread: [SwipeRowAction]
        private let archivedThread: [SwipeRowAction]

        init(language: AppLanguage) {
            markRead = .init(
                action: ConversationListAction.markRead.rawValue,
                title: AppLanguage.localized("Mark as Read", language: language),
                symbol: "checkmark.message", tint: .blue)
            markUnread = .init(
                action: ConversationListAction.markUnread.rawValue,
                title: AppLanguage.localized("Mark as Unread", language: language),
                symbol: "message.badge", tint: .blue)
            let archive = SwipeRowAction(
                action: ConversationListAction.archive.rawValue,
                title: AppLanguage.localized("Archive", language: language),
                symbol: "archivebox", tint: .indigo)
            let unarchive = SwipeRowAction(
                action: ConversationListAction.unarchive.rawValue,
                title: AppLanguage.localized("Unarchive", language: language),
                symbol: "tray", tint: .indigo)
            let notifications = SwipeRowAction(
                action: ConversationListAction.notificationSettings.rawValue,
                title: AppLanguage.localized("Notification settings", language: language),
                symbol: "bell", tint: .orange)
            activeChat = [archive, notifications]
            archivedChat = [unarchive, notifications]
            activeThread = [
                archive,
                SwipeRowAction(
                    action: ConversationListAction.muteThread.rawValue,
                    title: AppLanguage.localized("Mute thread", language: language),
                    symbol: "bell.slash", tint: .orange),
            ]
            mutedThread = [
                archive,
                SwipeRowAction(
                    action: ConversationListAction.unmuteThread.rawValue,
                    title: AppLanguage.localized("Unmute thread", language: language),
                    symbol: "bell", tint: .orange),
            ]
            archivedThread = [unarchive]
        }

        func leading(for item: ConversationListItem) -> SwipeRowAction? {
            guard item.readThroughMessageID != nil else { return nil }
            if item.unreadCount > 0 { return markRead }
            if case .chat = item { return markUnread }
            // Threads have no mark-unread endpoint.
            return nil
        }

        func trailing(for item: ConversationListItem, archived: Bool) -> [SwipeRowAction] {
            if case .chat = item { return archived ? archivedChat : activeChat }
            if archived { return archivedThread }
            if case .thread(let thread) = item, thread.isMuted == true { return mutedThread }
            return activeThread
        }
    }

    private struct Key: Equatable {
        let language: AppLanguage
        let localeIdentifier: String
        let preferredLanguages: [String]
    }

    private var key: Key?
    private var cached: Actions?

    func actions(language: AppLanguage, locale: Locale) -> Actions {
        // Store value snapshots, not an autoupdating Locale whose identity can
        // remain equal after the system language/region changes.
        let next = Key(
            language: language, localeIdentifier: locale.identifier,
            preferredLanguages: language == .system ? Locale.preferredLanguages : [])
        if key == next, let cached { return cached }
        let actions = Actions(language: language)
        key = next
        cached = actions
        return actions
    }
}

private struct ConversationListDeliveryIndicator: View {
    let item: ConversationListItem
    let hasDraft: Bool
    let pending: LocalOutgoingMessage?
    let currentUserID: Int32
    @ObservedObject var receipts: ConversationListReadReceipts

    var body: some View {
        if let status = item.deliveryStatus(
            currentUserID: currentUserID, hasDraft: hasDraft, pending: pending,
            readThrough: receipts.values[item.id])
        {
            MessageDeliveryStatusView(status: status, size: 12)
        }
    }
}

/// The visual layout is shared by conversations and the archive shortcut.
struct ConversationListRowContent<
    Avatar: View, Title: View, TitleAccessory: View, Subtitle: View, SubtitleAccessories: View
>: View {
    private let isWide: Bool
    private let isSelected: Bool
    private let avatar: Avatar
    private let title: Title
    private let titleAccessory: TitleAccessory
    private let subtitle: Subtitle
    private let subtitleAccessories: SubtitleAccessories
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var subtitleHeight: CGFloat = 19

    init(
        isWide: Bool, isSelected: Bool = false,
        @ViewBuilder avatar: (CGFloat) -> Avatar,
        @ViewBuilder title: () -> Title,
        @ViewBuilder titleAccessory: () -> TitleAccessory,
        @ViewBuilder subtitle: () -> Subtitle,
        @ViewBuilder subtitleAccessories: () -> SubtitleAccessories
    ) {
        self.isWide = isWide
        self.isSelected = isSelected
        self.avatar = avatar(ConversationListMetrics.avatarDiameter(isWide: isWide))
        self.title = title()
        self.titleAccessory = titleAccessory()
        self.subtitle = subtitle()
        self.subtitleAccessories = subtitleAccessories()
    }

    private var titleLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: ChahuaTheme.Spacing.medium))
    }

    var body: some View {
        let desktop = ConversationListMetrics.usesDesktopDensity(isWide: isWide)
        HStack(spacing: desktop ? 10 : (isWide ? 8 : ChahuaTheme.Spacing.medium)) {
            avatar
            VStack(alignment: .leading, spacing: desktop ? 3 : 4) {
                titleLayout {
                    title
                        .font(desktop ? .system(size: 14, weight: .semibold) : .headline)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    titleAccessory
                }
                HStack(spacing: ChahuaTheme.Spacing.medium) {
                    subtitle
                        .modifier(ConversationListSubtitleStyle(isSelected: isSelected))
                    subtitleAccessories
                }
                .frame(minHeight: desktop ? 16 : subtitleHeight)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(ConversationListRowLayout())
        .foregroundStyle(isSelected ? Color.white : Color.primary)
    }
}

struct ConversationListActivityBadge<Content: View>: View {
    var isSingleCharacter = true
    // A neutral badge has no accent color.
    var accent: ConversationUnreadBadgeColor? = nil
    @ViewBuilder let content: Content
    @Environment(\.isWideChatLayout) private var isWideChatLayout

    var body: some View {
        let desktop = ConversationListMetrics.usesDesktopDensity(isWide: isWideChatLayout)
        RoundChipLayout(isCircular: isSingleCharacter) {
            content
                .font(desktop ? .system(size: 11, weight: .semibold) : .caption.weight(.semibold))
                .foregroundStyle(accent == nil ? Color.primary : Color.white)
                .padding(.horizontal, desktop ? 5 : 8)
                .padding(.vertical, 2)
                .frame(minHeight: desktop ? 18 : nil)
        }
        .background {
            if let accent {
                Capsule(style: .circular).fill(accent.color)
            } else {
                Capsule(style: .circular).fill(.quaternary)
            }
        }
        .fixedSize()
    }
}

/// Keep archive and conversation rows aligned without clipping scaled content.
struct ConversationListRowLayout: ViewModifier {
    @Environment(\.isWideChatLayout) private var isWideChatLayout

    func body(content: Content) -> some View {
        let desktop = ConversationListMetrics.usesDesktopDensity(isWide: isWideChatLayout)
        content
            .padding(
                .horizontal, desktop ? 10 : (isWideChatLayout ? 8 : ChatSplitMetrics.outerInset)
            )
            .padding(.vertical, 10)
            .frame(minHeight: desktop ? 60 : 68)
    }
}

/// The archived entry and conversation rows use the same secondary line
/// typography even though their navigation and trailing metadata differ.
struct ConversationListSubtitleStyle: ViewModifier {
    let isSelected: Bool
    @Environment(\.isWideChatLayout) private var isWideChatLayout

    func body(content: Content) -> some View {
        content
            .font(
                ConversationListMetrics.usesDesktopDensity(isWide: isWideChatLayout)
                    ? .system(size: 13) : .body
            )
            .foregroundStyle(isSelected ? Color.white.opacity(0.88) : Color.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum ConversationListMetrics {
    // Pointer-driven macOS sidebars use the reference's denser typography and
    // 40-point avatars; wide iPad sidebars retain iPhone-sized touch targets.
    static func usesDesktopDensity(isWide: Bool) -> Bool {
        #if os(macOS)
            isWide
        #else
            false
        #endif
    }

    static func avatarDiameter(isWide: Bool) -> CGFloat {
        usesDesktopDensity(isWide: isWide) ? 40 : 48
    }
}

#if DEBUG
    #Preview("Conversation rows") {
        ConversationListRowPreview()
    }

    struct ConversationListRowPreview: View {
        private let store: ChatStore
        private let examples: [(label: String, item: ConversationListItem, draft: String)]

        init() {
            let client = FixtureReactionClient()
            let queue = OutgoingMessageQueue(
                apiClient: client,
                storage: AccountLocalStoreOwner(factory: { _ in throw CancellationError() }),
                onInvalidToken: {})
            store = ChatStore(apiClient: client, outgoingQueue: queue, onInvalidToken: {})

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let message = try! decoder.decode(
                MessagePreview.self,
                from: Data(
                    """
                    {
                        "id": "1", "clientGeneratedId": "preview-client",
                        "createdAt": "2026-09-10T08:00:00Z",
                        "sender": {"uid": 2, "gender": 0, "name": "Ada"},
                        "messageType": "text", "message": "Hi @[uid:2], the latest designs are ready for review.",
                        "attachments": [], "mentions": [{"uid": 2, "gender": 0, "username": "Grace"}], "isDeleted": false
                    }
                    """.utf8))
            let outgoing = MessagePreview(
                id: MessageID(2), clientGeneratedId: "outgoing-preview",
                createdAt: message.createdAt,
                sender: User(uid: 1, gender: 0, name: "You", avatarUrl: nil, userGroup: nil),
                messageType: .text, message: "The latest designs are ready for review.")

            func chat(
                _ id: String, name: String, kind: ChatKind = .group, unread: Int64 = 0,
                muted: Bool = false, preview: MessagePreview? = nil
            ) -> ConversationListItem {
                let preview = preview ?? message
                return .chat(
                    ChatListItem(
                        id: id, name: name, lastMessageAt: preview.createdAt,
                        unreadCount: unread, lastMessage: preview,
                        mutedUntil: muted ? .distantFuture : nil, archived: false, kind: kind,
                        peer: kind == .dm ? MemberSummary(uid: 2, username: name, gender: 0) : nil))
            }

            func thread(_ id: String, unread: Int64) -> ConversationListItem {
                .thread(
                    ThreadListItem(
                        chatId: id, chatName: "Design team", threadRootMessage: message,
                        lastReply: message, replyCount: 8,
                        lastReplyAt: message.createdAt, unreadCount: unread,
                        chatKind: .group, subscribedAt: message.createdAt, archived: false))
            }

            examples = [
                (
                    "Outgoing · sent",
                    chat("outgoing-sent", name: "Single check", kind: .dm, preview: outgoing), ""
                ),
                (
                    "Outgoing · read",
                    chat("outgoing-read", name: "Double check", kind: .dm, preview: outgoing), ""
                ),
                (
                    "Outgoing · group",
                    chat("outgoing-group", name: "Group stays single", preview: outgoing), ""
                ),
                (
                    "Outgoing · draft",
                    chat("outgoing-draft", name: "Draft hides check", kind: .dm, preview: outgoing),
                    "Not sent yet"
                ),
                ("Group · unread", chat("group-unread", name: "Design team", unread: 3), ""),
                ("Group · read", chat("group-read", name: "Weekend plans"), ""),
                ("DM · unread", chat("dm-unread", name: "Ada Lovelace", kind: .dm, unread: 2), ""),
                ("DM · read", chat("dm-read", name: "Grace Hopper", kind: .dm), ""),
                ("Thread · unread", thread("thread-unread", unread: 4), ""),
                ("Thread · read", thread("thread-read", unread: 0), ""),
                (
                    "Muted · unread",
                    chat("muted-unread", name: "Announcements", unread: 12, muted: true), ""
                ),
                ("Muted · read", chat("muted-read", name: "Community", muted: true), ""),
                ("Unread · 99+", chat("many-unread", name: "General", unread: 154), ""),
                ("Draft", chat("draft", name: "Design team"), "Let's review the latest updates."),
            ]
            let version = store.listReadReceipts.snapshot()
            for id in ["outgoing-read", "outgoing-group", "outgoing-draft"] {
                store.listReadReceipts.accept(outgoing.id, for: .init(chatID: id), version: version)
            }
        }

        var body: some View {
            List {
                ForEach(examples.indices, id: \.self) { index in
                    let example = examples[index]
                    ConversationListRow(
                        item: example.item, draft: example.draft,
                        store: store, currentUserID: 1, isSelected: index == 0
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(index == 0 ? ChahuaTheme.ChatList.primary : Color.clear)
                }
            }
            .safeAreaPadding()
            .listStyle(.plain)
            .frame(width: 400, height: 900)
        }
    }
#endif
