import Foundation

public enum UnreadCategory: String, Codable, Hashable, Sendable {
    case group, dm, thread
}

/// An absolute read projection; the wire embeds the conversation key at the same level.
public struct UnreadState: Codable, Hashable, Sendable {
    public let conversation: ConversationRef
    public let category: UnreadCategory
    public let archived: Bool
    public let muted: Bool
    public let mutedUntil: Date?
    public let muteOverride: Bool?
    public let subscribed: Bool?
    public let lastReadMessageId: MessageID?
    public let reactionsReadAt: Date?
    public let unreadMessageCount: Int64
    public let hasUnreadMention: Bool
    public let hasUnreadReaction: Bool

    public init(
        conversation: ConversationRef, category: UnreadCategory, archived: Bool, muted: Bool,
        mutedUntil: Date? = nil, muteOverride: Bool? = nil, subscribed: Bool? = nil,
        lastReadMessageId: MessageID? = nil, reactionsReadAt: Date? = nil,
        unreadMessageCount: Int64, hasUnreadMention: Bool = false, hasUnreadReaction: Bool = false
    ) {
        self.conversation = conversation
        self.category = category
        self.archived = archived
        self.muted = muted
        self.mutedUntil = mutedUntil
        self.muteOverride = muteOverride
        self.subscribed = subscribed
        self.lastReadMessageId = lastReadMessageId
        self.reactionsReadAt = reactionsReadAt
        self.unreadMessageCount = unreadMessageCount
        self.hasUnreadMention = hasUnreadMention
        self.hasUnreadReaction = hasUnreadReaction
    }

    private enum CodingKeys: String, CodingKey {
        case category, archived, muted, mutedUntil, muteOverride, subscribed, lastReadMessageId
        case reactionsReadAt, unreadMessageCount, hasUnreadMention, hasUnreadReaction
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            conversation: ConversationRef(from: decoder),
            category: fields.decode(UnreadCategory.self, forKey: .category),
            archived: fields.decode(Bool.self, forKey: .archived),
            muted: fields.decode(Bool.self, forKey: .muted),
            mutedUntil: fields.decodeIfPresent(Date.self, forKey: .mutedUntil),
            muteOverride: fields.decodeIfPresent(Bool.self, forKey: .muteOverride),
            subscribed: fields.decodeIfPresent(Bool.self, forKey: .subscribed),
            lastReadMessageId: fields.decode(MessageID?.self, forKey: .lastReadMessageId),
            reactionsReadAt: fields.decode(Date?.self, forKey: .reactionsReadAt),
            unreadMessageCount: fields.decode(Int64.self, forKey: .unreadMessageCount),
            hasUnreadMention: fields.decode(Bool.self, forKey: .hasUnreadMention),
            hasUnreadReaction: fields.decode(Bool.self, forKey: .hasUnreadReaction))
    }

    public func encode(to encoder: any Encoder) throws {
        try conversation.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(category, forKey: .category)
        try fields.encode(archived, forKey: .archived)
        try fields.encode(muted, forKey: .muted)
        try fields.encodeIfPresent(mutedUntil, forKey: .mutedUntil)
        try fields.encodeIfPresent(muteOverride, forKey: .muteOverride)
        try fields.encodeIfPresent(subscribed, forKey: .subscribed)
        try fields.encode(lastReadMessageId, forKey: .lastReadMessageId)
        try fields.encode(reactionsReadAt, forKey: .reactionsReadAt)
        try fields.encode(unreadMessageCount, forKey: .unreadMessageCount)
        try fields.encode(hasUnreadMention, forKey: .hasUnreadMention)
        try fields.encode(hasUnreadReaction, forKey: .hasUnreadReaction)
    }

    public var readState: ReadStateResponse {
        .init(
            lastReadMessageId: lastReadMessageId, unreadCount: unreadMessageCount,
            unreadMentions: hasUnreadMention ? 1 : 0, unreadReactions: hasUnreadReaction ? 1 : 0)
    }
}

/// An absent receipt is an explicit revocation, not an omitted field to merge around.
public struct ListReadState: Codable, Hashable, Sendable {
    public let state: UnreadState
    public let peerLastReadMessageId: MessageID?

    public init(state: UnreadState, peerLastReadMessageId: MessageID? = nil) {
        self.state = state
        self.peerLastReadMessageId = peerLastReadMessageId
    }

    private enum CodingKeys: String, CodingKey { case peerLastReadMessageId }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            state: UnreadState(from: decoder),
            peerLastReadMessageId: fields.decode(MessageID?.self, forKey: .peerLastReadMessageId))
    }

    public func encode(to encoder: any Encoder) throws {
        try state.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(peerLastReadMessageId, forKey: .peerLastReadMessageId)
    }

    public var key: ConversationKey {
        .init(chatID: state.conversation.chatId, threadID: state.conversation.threadId?.description)
    }
}

public struct ChatEntry: Codable, Sendable {
    public let read: ListReadState
    public let kind: ChatKind
    public let membershipMessagePolicy: MembershipMessagePolicy
    public let name: String
    public let avatar: String?
    public let peer: MemberSummary?
    public let lastMessageAt: Date?
    public let lastMessage: MessageResponse?

    public init(
        read: ListReadState, kind: ChatKind, membershipMessagePolicy: MembershipMessagePolicy,
        name: String, avatar: String? = nil, peer: MemberSummary? = nil,
        lastMessageAt: Date? = nil, lastMessage: MessageResponse? = nil
    ) {
        self.read = read
        self.kind = kind
        self.membershipMessagePolicy = membershipMessagePolicy
        self.name = name
        self.avatar = avatar
        self.peer = peer
        self.lastMessageAt = lastMessageAt
        self.lastMessage = lastMessage
    }

    public var id: String { read.key.chatID }

    private enum CodingKeys: String, CodingKey {
        case kind, membershipMessagePolicy, name, avatar, peer, lastMessageAt, lastMessage
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            read: ListReadState(from: decoder), kind: fields.decode(ChatKind.self, forKey: .kind),
            membershipMessagePolicy: fields.decode(
                MembershipMessagePolicy.self, forKey: .membershipMessagePolicy),
            name: fields.decode(String.self, forKey: .name),
            avatar: fields.decodeIfPresent(String.self, forKey: .avatar),
            peer: fields.decodeIfPresent(MemberSummary.self, forKey: .peer),
            lastMessageAt: fields.decodeIfPresent(Date.self, forKey: .lastMessageAt),
            lastMessage: fields.decode(MessageResponse?.self, forKey: .lastMessage))
    }

    public func encode(to encoder: any Encoder) throws {
        try read.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(kind, forKey: .kind)
        try fields.encode(membershipMessagePolicy, forKey: .membershipMessagePolicy)
        try fields.encode(name, forKey: .name)
        try fields.encode(avatar, forKey: .avatar)
        try fields.encode(peer, forKey: .peer)
        try fields.encode(lastMessageAt, forKey: .lastMessageAt)
        try fields.encode(lastMessage, forKey: .lastMessage)
    }

    public var listItem: ChatListItem {
        let state = read.state
        let counts = state.readState
        return .init(
            id: id, name: name, avatar: avatar, lastMessageAt: lastMessageAt,
            unreadCount: counts.unreadCount, unreadMentions: counts.unreadMentions,
            unreadReactions: counts.unreadReactions, lastReadMessageId: state.lastReadMessageId,
            peerLastReadMessageId: read.peerLastReadMessageId,
            lastMessage: lastMessage?.replyPreview,
            mutedUntil: state.mutedUntil, muteOverride: state.muteOverride, isMuted: state.muted,
            archived: state.archived, kind: kind, peer: peer,
            membershipMessagePolicy: membershipMessagePolicy, reactionsReadAt: state.reactionsReadAt
        )
    }
}

public struct ThreadEntry: Codable, Sendable {
    public let read: ListReadState
    public let chatKind: ChatKind
    public let chatName: String
    public let chatAvatar: String?
    public let peer: MemberSummary?
    public let threadRootMessage: MessagePreview
    public let subscribedAt: Date
    public let replyCount: Int64
    public let lastReplyAt: Date
    public let lastReply: MessageResponse?

    public init(
        read: ListReadState, chatKind: ChatKind, chatName: String, chatAvatar: String? = nil,
        peer: MemberSummary? = nil, threadRootMessage: MessagePreview, subscribedAt: Date,
        replyCount: Int64, lastReplyAt: Date, lastReply: MessageResponse? = nil
    ) {
        self.read = read
        self.chatKind = chatKind
        self.chatName = chatName
        self.chatAvatar = chatAvatar
        self.peer = peer
        self.threadRootMessage = threadRootMessage
        self.subscribedAt = subscribedAt
        self.replyCount = replyCount
        self.lastReplyAt = lastReplyAt
        self.lastReply = lastReply
    }

    private enum CodingKeys: String, CodingKey {
        case chatKind, chatName, chatAvatar, peer, threadRootMessage, subscribedAt, replyCount
        case lastReplyAt, lastReply
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            read: ListReadState(from: decoder),
            chatKind: fields.decode(ChatKind.self, forKey: .chatKind),
            chatName: fields.decode(String.self, forKey: .chatName),
            chatAvatar: fields.decodeIfPresent(String.self, forKey: .chatAvatar),
            peer: fields.decodeIfPresent(MemberSummary.self, forKey: .peer),
            threadRootMessage: fields.decode(MessagePreview.self, forKey: .threadRootMessage),
            subscribedAt: fields.decode(Date.self, forKey: .subscribedAt),
            replyCount: fields.decode(Int64.self, forKey: .replyCount),
            lastReplyAt: fields.decode(Date.self, forKey: .lastReplyAt),
            lastReply: fields.decode(MessageResponse?.self, forKey: .lastReply))
    }

    public func encode(to encoder: any Encoder) throws {
        try read.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(chatKind, forKey: .chatKind)
        try fields.encode(chatName, forKey: .chatName)
        try fields.encode(chatAvatar, forKey: .chatAvatar)
        try fields.encode(peer, forKey: .peer)
        try fields.encode(threadRootMessage, forKey: .threadRootMessage)
        try fields.encode(subscribedAt, forKey: .subscribedAt)
        try fields.encode(replyCount, forKey: .replyCount)
        try fields.encode(lastReplyAt, forKey: .lastReplyAt)
        try fields.encode(lastReply, forKey: .lastReply)
    }

    public var listItem: ThreadListItem {
        let state = read.state
        let counts = state.readState
        return .init(
            chatId: read.key.chatID, chatName: chatName, chatAvatar: chatAvatar,
            threadRootMessage: threadRootMessage, peer: peer, lastReply: lastReply?.replyPreview,
            replyCount: replyCount, lastReplyAt: lastReplyAt, unreadCount: counts.unreadCount,
            unreadMentions: counts.unreadMentions, unreadReactions: counts.unreadReactions,
            lastReadMessageId: state.lastReadMessageId,
            peerLastReadMessageId: read.peerLastReadMessageId, chatKind: chatKind,
            subscribedAt: subscribedAt, archived: state.archived,
            reactionsReadAt: state.reactionsReadAt,
            // Archived list summaries report effective silence, not the saved setting.
            isMuted: state.archived ? nil : state.muted)
    }
}

@propertyWrapper
struct DecimalListRevision: Codable, Sendable {
    var wrappedValue: Int64

    init(wrappedValue: Int64) { self.wrappedValue = wrappedValue }

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        let text = try value.decode(String.self)
        guard let revision = Int64(text), revision >= 0, text == String(revision) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid revision")
        }
        wrappedValue = revision
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(String(wrappedValue))
    }
}

/// One atomic account-list projection. Reset cursors start a replacement baseline;
/// callers follow the returned cursor through enumeration and catch-up.
public struct ConversationDifference: Codable, Sendable {
    public let cursor: String
    public let complete: Bool
    /// Open-ended server reason. Every non-nil value has the same reset semantics.
    public let reset: String?
    public let chatSettings: ChatSettings
    public let notificationSettings: NotificationSettingsResponse
    @DecimalListRevision private var shared: Int64
    @DecimalListRevision private var personal: Int64
    public var sharedRevision: Int64 { shared }
    public var personalRevision: Int64 { personal }
    public let chats: [ChatEntry]
    public let threads: [ThreadEntry]
    public let unreadStates: [ListReadState]
    public let removed: [ConversationRef]

    private enum CodingKeys: String, CodingKey {
        case cursor, complete, reset, chatSettings, notificationSettings, chats, threads,
            unreadStates, removed
        case shared = "sharedRevision"
        case personal = "personalRevision"
    }

    public init(
        cursor: String, complete: Bool, reset: String? = nil,
        chatSettings: ChatSettings, notificationSettings: NotificationSettingsResponse,
        sharedRevision: Int64, personalRevision: Int64,
        chats: [ChatEntry] = [], threads: [ThreadEntry] = [],
        unreadStates: [ListReadState] = [], removed: [ConversationRef] = []
    ) {
        self.cursor = cursor
        self.complete = complete
        self.reset = reset
        self.chatSettings = chatSettings
        self.notificationSettings = notificationSettings
        shared = sharedRevision
        personal = personalRevision
        self.chats = chats
        self.threads = threads
        self.unreadStates = unreadStates
        self.removed = removed
    }

    /// A complete entry or removal takes precedence over a read-only change for that key.
    public var readOnlyPatches: [ListReadState] {
        guard !unreadStates.isEmpty else { return [] }
        let full = Set(chats.map(\.read.key) + threads.map(\.read.key))
        let removed = Set(removed)
        return unreadStates.filter {
            let scope = $0.state.conversation
            return !full.contains($0.key) && !removed.contains(scope)
                && !removed.contains(.init(chatId: scope.chatId))
        }
    }
}

/// Selective list entries never carry or advance an account checkpoint.
public struct ConversationEntries: Codable, Sendable {
    @DecimalListRevision private var shared: Int64
    @DecimalListRevision private var personal: Int64
    public var sharedRevision: Int64 { shared }
    public var personalRevision: Int64 { personal }
    public let chats: [ChatEntry]
    public let threads: [ThreadEntry]
    public let removed: [ConversationRef]

    private enum CodingKeys: String, CodingKey {
        case chats, threads, removed
        case shared = "sharedRevision"
        case personal = "personalRevision"
    }

    public init(
        sharedRevision: Int64, personalRevision: Int64,
        chats: [ChatEntry] = [], threads: [ThreadEntry] = [], removed: [ConversationRef] = []
    ) {
        shared = sharedRevision
        personal = personalRevision
        self.chats = chats
        self.threads = threads
        self.removed = removed
    }
}
