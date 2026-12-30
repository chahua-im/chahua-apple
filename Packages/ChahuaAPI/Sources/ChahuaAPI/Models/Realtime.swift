import Foundation

/// Every known server frame is typed; unknown future names do not decode their payload.
public enum RealtimeServerEvent: Decodable, Sendable {
    case pong
    case groupSpeakingModeChanged(GroupSpeakingModeResponse)
    case memberSpeakingModeChanged(MemberSpeakingModeResponse)
    case inviteJoinRequestsChanged(chatID: String)
    case chatMembershipChanged(ChatMembershipChangedPayload)
    case membershipMessagePolicyChanged(MembershipMessagePolicyChangedPayload)
    case chatSettingsChanged(ChatSettings)
    case message(MessageResponse)
    case messageUpdated(MessageResponse)
    case messageDeleted(MessageResponse)
    case messagesBulkDeleted(BulkDeletedPayload)
    case reactionUpdated(ReactionUpdatePayload)
    case messageSyncHello(Int)
    case messageSyncBatch(MessageSyncBatch)
    case messageSyncReady(chatID: String, cursor: String)
    case messageSyncReset(chatID: String, cursor: String, reason: MessageSyncResetReason)
    case messageSyncRevoked(chatID: String)
    case messageSyncPageResult(MessageSyncPageResult)
    case threadDiscoverySnapshot(ThreadDiscoverySnapshot)
    case messageSyncResumed
    case unreadSyncHello(Int)
    case notification(NotificationPayload)
    case presenceUpdate(PresenceUpdatePayload)
    case presenceSnapshot(PresenceSnapshotPayload)
    case conversationUnread(ConversationUnreadPayload)
    case conversationUnreadError(ConversationUnreadErrorPayload)
    case conversationStates(ConversationStatesPayload)
    case conversationStatesError(ConversationUnreadErrorPayload)
    case conversationReadStateChanged(ConversationReadStateChangedPayload)
    case threadUpdate(ThreadUpdatePayload)
    case threadMembershipChanged(ThreadMembershipChangedPayload)
    case chatArchiveStateChanged(ChatArchiveStateChangedPayload)
    case notificationSettingsChanged(NotificationSettingsResponse)
    case chatNotificationSettingChanged(ChatNotificationSettingResponse)
    case notificationExceptionsCleared(NotificationExceptionsCleared)
    case readReceiptChanged(ReadReceiptChangedPayload)
    case pinsReordered(PinOrderPayload)
    case pinAdded(PinUpdatePayload)
    case threadPinAdded(PinUpdatePayload)
    case pinRemoved(PinUpdatePayload)
    case threadPinRemoved(PinUpdatePayload)
    case stickerPackOrderUpdated(StickerPackOrderUpdatePayload)
    case stickerPackChanged(StickerPackChangedPayload)
    case friendRequestReceived(FriendRequestReceivedPayload)
    case friendRequestResolved(FriendRequestResolvedPayload)
    case friendshipRemoved(FriendshipRemovedPayload)
    case unknown(type: String)

    private enum CodingKeys: String, CodingKey { case type, payload }
    private enum SyncPayloadKeys: String, CodingKey {
        case version
        case chatID = "chatId"
        case cursor, reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "pong": self = .pong
        case "groupSpeakingModeChanged":
            self = .groupSpeakingModeChanged(
                try container.decode(GroupSpeakingModeResponse.self, forKey: .payload))
        case "memberSpeakingModeChanged":
            self = .memberSpeakingModeChanged(
                try container.decode(MemberSpeakingModeResponse.self, forKey: .payload))
        case "inviteJoinRequestsChanged":
            let payload = try container.nestedContainer(
                keyedBy: SyncPayloadKeys.self, forKey: .payload)
            self = .inviteJoinRequestsChanged(
                chatID: try payload.decode(String.self, forKey: .chatID))
        case "chatMembershipChanged":
            self = .chatMembershipChanged(
                try container.decode(ChatMembershipChangedPayload.self, forKey: .payload))
        case "membershipMessagePolicyChanged":
            self = .membershipMessagePolicyChanged(
                try container.decode(MembershipMessagePolicyChangedPayload.self, forKey: .payload))
        case "chatSettingsChanged":
            self = .chatSettingsChanged(
                try container.decode(ChatSettings.self, forKey: .payload))
        case "message":
            self = .message(try container.decode(MessageResponse.self, forKey: .payload))
        case "messageUpdated":
            self = .messageUpdated(try container.decode(MessageResponse.self, forKey: .payload))
        case "messageDeleted":
            self = .messageDeleted(try container.decode(MessageResponse.self, forKey: .payload))
        case "messagesBulkDeleted":
            self = .messagesBulkDeleted(
                try container.decode(BulkDeletedPayload.self, forKey: .payload))
        case "reactionUpdated":
            self = .reactionUpdated(
                try container.decode(ReactionUpdatePayload.self, forKey: .payload))
        case "messageSyncHello":
            let payload = try container.nestedContainer(
                keyedBy: SyncPayloadKeys.self, forKey: .payload)
            self = .messageSyncHello(try payload.decode(Int.self, forKey: .version))
        case "messageSyncBatch":
            self = .messageSyncBatch(try container.decode(MessageSyncBatch.self, forKey: .payload))
        case "messageSyncReady":
            let payload = try container.nestedContainer(
                keyedBy: SyncPayloadKeys.self, forKey: .payload)
            self = .messageSyncReady(
                chatID: try payload.decode(String.self, forKey: .chatID),
                cursor: try payload.decode(String.self, forKey: .cursor))
        case "messageSyncReset":
            let payload = try container.nestedContainer(
                keyedBy: SyncPayloadKeys.self, forKey: .payload)
            self = .messageSyncReset(
                chatID: try payload.decode(String.self, forKey: .chatID),
                cursor: try payload.decode(String.self, forKey: .cursor),
                reason: try payload.decode(MessageSyncResetReason.self, forKey: .reason))
        case "messageSyncRevoked":
            let payload = try container.nestedContainer(
                keyedBy: SyncPayloadKeys.self, forKey: .payload)
            self = .messageSyncRevoked(chatID: try payload.decode(String.self, forKey: .chatID))
        case "messageSyncPageResult":
            self = .messageSyncPageResult(
                try container.decode(MessageSyncPageResult.self, forKey: .payload))
        case "threadDiscoverySnapshot":
            self = .threadDiscoverySnapshot(
                try container.decode(ThreadDiscoverySnapshot.self, forKey: .payload))
        case "messageSyncResumed":
            _ = try container.nestedContainer(keyedBy: SyncPayloadKeys.self, forKey: .payload)
            self = .messageSyncResumed
        case "unreadSyncHello":
            let payload = try container.nestedContainer(
                keyedBy: SyncPayloadKeys.self, forKey: .payload)
            self = .unreadSyncHello(try payload.decode(Int.self, forKey: .version))
        case "notification":
            self = .notification(
                try container.decode(NotificationPayload.self, forKey: .payload))
        case "presenceUpdate":
            self = .presenceUpdate(
                try container.decode(PresenceUpdatePayload.self, forKey: .payload))
        case "presenceSnapshot":
            self = .presenceSnapshot(
                try container.decode(PresenceSnapshotPayload.self, forKey: .payload))
        case "conversationUnread":
            self = .conversationUnread(
                try container.decode(ConversationUnreadPayload.self, forKey: .payload))
        case "conversationUnreadError":
            self = .conversationUnreadError(
                try container.decode(ConversationUnreadErrorPayload.self, forKey: .payload))
        case "conversationStates":
            self = .conversationStates(
                try container.decode(ConversationStatesPayload.self, forKey: .payload))
        case "conversationStatesError":
            self = .conversationStatesError(
                try container.decode(ConversationUnreadErrorPayload.self, forKey: .payload))
        case "conversationReadStateChanged":
            self = .conversationReadStateChanged(
                try container.decode(ConversationReadStateChangedPayload.self, forKey: .payload))
        case "threadUpdate":
            self = .threadUpdate(try container.decode(ThreadUpdatePayload.self, forKey: .payload))
        case "threadMembershipChanged":
            self = .threadMembershipChanged(
                try container.decode(ThreadMembershipChangedPayload.self, forKey: .payload))
        case "chatArchiveStateChanged":
            self = .chatArchiveStateChanged(
                try container.decode(ChatArchiveStateChangedPayload.self, forKey: .payload))
        case "notificationSettingsChanged":
            self = .notificationSettingsChanged(
                try container.decode(NotificationSettingsResponse.self, forKey: .payload))
        case "chatNotificationSettingChanged":
            self = .chatNotificationSettingChanged(
                try container.decode(ChatNotificationSettingResponse.self, forKey: .payload))
        case "notificationExceptionsCleared":
            self = .notificationExceptionsCleared(
                try container.decode(NotificationExceptionsCleared.self, forKey: .payload))
        case "readReceiptChanged":
            self = .readReceiptChanged(
                try container.decode(ReadReceiptChangedPayload.self, forKey: .payload))
        case "pinsReordered":
            self = .pinsReordered(try container.decode(PinOrderPayload.self, forKey: .payload))
        case "pinAdded":
            self = .pinAdded(try container.decode(PinUpdatePayload.self, forKey: .payload))
        case "threadPinAdded":
            self = .threadPinAdded(try container.decode(PinUpdatePayload.self, forKey: .payload))
        case "pinRemoved":
            self = .pinRemoved(try container.decode(PinUpdatePayload.self, forKey: .payload))
        case "threadPinRemoved":
            self = .threadPinRemoved(try container.decode(PinUpdatePayload.self, forKey: .payload))
        case "stickerPackChanged":
            self = .stickerPackChanged(
                try container.decode(StickerPackChangedPayload.self, forKey: .payload))
        case "stickerPackOrderUpdated":
            self = .stickerPackOrderUpdated(
                try container.decode(StickerPackOrderUpdatePayload.self, forKey: .payload))
        case "friendRequestReceived":
            self = .friendRequestReceived(
                try container.decode(FriendRequestReceivedPayload.self, forKey: .payload))
        case "friendRequestResolved":
            self = .friendRequestResolved(
                try container.decode(FriendRequestResolvedPayload.self, forKey: .payload))
        case "friendshipRemoved":
            self = .friendshipRemoved(
                try container.decode(FriendshipRemovedPayload.self, forKey: .payload))
        default: self = .unknown(type: type)
        }
    }
}

public enum NotificationType: String, Codable, Hashable, Sendable {
    case mention
    case reply
    case reaction
}

/// Recipient-directed activity, distinct from the public reaction summary update.
public struct NotificationPayload: Decodable, Sendable {
    public let actorName: String?
    public let actorUid: Int32
    public let chatId: String
    public let messageId: MessageID
    public let notificationType: NotificationType
    public let threadRootId: MessageID?
    public let reaction: ReactionChange?

    public init(
        actorName: String? = nil, actorUid: Int32, chatId: String, messageId: MessageID,
        notificationType: NotificationType, threadRootId: MessageID? = nil,
        reaction: ReactionChange? = nil
    ) {
        self.actorName = actorName
        self.actorUid = actorUid
        self.chatId = chatId
        self.messageId = messageId
        self.notificationType = notificationType
        self.threadRootId = threadRootId
        self.reaction = reaction
    }
}

public struct ReadReceiptChangedPayload: Decodable, Sendable {
    public let chatId: String
    public let privacyChanged: Bool?
    public let readerUid: Int32?
    public let threadRootId: MessageID?
    /// Without a cursor this event only invalidates the cached receipt.
    public let peerLastReadMessageId: MessageID?
    private let revision: DecimalListRevision?
    public var personalRevision: Int64? { revision?.wrappedValue }

    private enum CodingKeys: String, CodingKey {
        case chatId, privacyChanged, readerUid, threadRootId, peerLastReadMessageId
        case revision = "personalRevision"
    }

    public init(
        chatId: String, privacyChanged: Bool? = nil, readerUid: Int32? = nil,
        threadRootId: MessageID? = nil, peerLastReadMessageId: MessageID? = nil,
        personalRevision: Int64? = nil
    ) {
        self.chatId = chatId
        self.privacyChanged = privacyChanged
        self.readerUid = readerUid
        self.threadRootId = threadRootId
        self.peerLastReadMessageId = peerLastReadMessageId
        self.revision = personalRevision.map(DecimalListRevision.init(wrappedValue:))
    }
}

public struct BulkDeletedPayload: Decodable, Sendable {
    public let chatId: String
    public let messageIds: [MessageID]
    public let complete: Bool?
    public let threadRootIds: [MessageID]?

    public init(
        chatId: String, messageIds: [MessageID], complete: Bool? = nil,
        threadRootIds: [MessageID]? = nil
    ) {
        self.chatId = chatId
        self.messageIds = messageIds
        self.complete = complete
        self.threadRootIds = threadRootIds
    }
}

public struct ReactionUpdatePayload: Decodable, Sendable {
    public let messageId: MessageID
    public let chatId: String
    public let reactions: [ReactionSummary]

    public init(messageId: MessageID, chatId: String, reactions: [ReactionSummary]) {
        self.messageId = messageId
        self.chatId = chatId
        self.reactions = reactions
    }
}

public struct ThreadUpdatePayload: Decodable, Sendable {
    public let threadRootId: String
    public let chatId: String
    public let lastReplyAt: Date
    public let replyCount: Int64

    public init(threadRootId: String, chatId: String, lastReplyAt: Date, replyCount: Int64) {
        self.threadRootId = threadRootId
        self.chatId = chatId
        self.lastReplyAt = lastReplyAt
        self.replyCount = replyCount
    }
}

public struct ChatArchiveStateChangedPayload: Decodable, Sendable {
    public let chatId: String
    public let archived: Bool
    public let mutedUntil: Date?

    public init(chatId: String, archived: Bool, mutedUntil: Date? = nil) {
        self.chatId = chatId
        self.archived = archived
        self.mutedUntil = mutedUntil
    }
}

public struct PresenceUpdatePayload: Decodable, Sendable {
    public let activeConnections: UInt32

    public init(activeConnections: UInt32) {
        self.activeConnections = activeConnections
    }
}

/// Server-authoritative approximation when exact presence is not shared.
public enum LastSeenBucket: String, Codable, CaseIterable, Sendable {
    case recently
    case withinWeek
    case withinMonth
    case longAgo
}

/// Exact presence and privacy-filtered approximations are mutually exclusive server fields.
public struct UserPresenceResponse: Decodable, Equatable, Sendable {
    public let uid: Int32
    public let online: Bool
    public let away: Bool?
    public let lastSeenAt: Date?
    public let lastSeenBucket: LastSeenBucket?

    public init(
        uid: Int32, online: Bool, away: Bool? = nil, lastSeenAt: Date? = nil,
        lastSeenBucket: LastSeenBucket? = nil
    ) {
        self.uid = uid
        self.online = online
        self.away = away
        self.lastSeenAt = lastSeenAt
        self.lastSeenBucket = lastSeenBucket
    }
}

/// Aggregate presence for a regular group; chat IDs remain opaque decimal strings.
public struct GroupPresenceResponse: Decodable, Equatable, Sendable {
    public let chatId: String
    public let memberCount: UInt32
    public let onlineCount: UInt32

    public init(chatId: String, memberCount: UInt32, onlineCount: UInt32) {
        self.chatId = chatId
        self.memberCount = memberCount
        self.onlineCount = onlineCount
    }
}

/// An absolute watch response. Omitted entities are unavailable or unauthorized.
public struct PresenceSnapshotPayload: Decodable, Sendable {
    /// Echoed when supplied by the client; absence is distinct from zero.
    public let requestId: UInt64?
    public let users: [UserPresenceResponse]
    public let groups: [GroupPresenceResponse]

    public init(
        requestId: UInt64? = nil, users: [UserPresenceResponse], groups: [GroupPresenceResponse]
    ) {
        self.requestId = requestId
        self.users = users
        self.groups = groups
    }
}

public struct ThreadMembershipChangedPayload: Decodable, Sendable {
    public let threadRootId: String
    public let chatId: String
    public let status: ThreadSubscriptionStatus?

    public init(threadRootId: String, chatId: String, status: ThreadSubscriptionStatus? = nil) {
        self.threadRootId = threadRootId
        self.chatId = chatId
        self.status = status
    }
}

public struct PinUpdatePayload: Decodable, Sendable {
    public let chatId: String
    public let pinId: String
    public let messageId: MessageID
    public let threadRootId: String?
    public let pin: PinResponse?

    public init(
        chatId: String, pinId: String, messageId: MessageID, threadRootId: String? = nil,
        pin: PinResponse? = nil
    ) {
        self.chatId = chatId
        self.pinId = pinId
        self.messageId = messageId
        self.threadRootId = threadRootId
        self.pin = pin
    }
}

public struct PinOrderPayload: Codable, Sendable {
    public let chatId: String
    public let threadRootId: String?
    public let pinIds: [String]

    public init(chatId: String, threadRootId: String? = nil, pinIds: [String]) {
        self.chatId = chatId
        self.threadRootId = threadRootId
        self.pinIds = pinIds
    }
}

public struct PinResponse: Decodable, Sendable {
    public let id: String
    public let chatId: String
    public let threadRootId: String?
    public let message: MessageResponse
    public let pinnedBy: Int32
    public let pinnedAt: Date
    public let sortOrder: Int?
    public let expiresAt: Date?

    public init(
        id: String, chatId: String, threadRootId: String? = nil, message: MessageResponse,
        pinnedBy: Int32, pinnedAt: Date, expiresAt: Date? = nil, sortOrder: Int? = nil
    ) {
        self.id = id
        self.chatId = chatId
        self.threadRootId = threadRootId
        self.message = message
        self.pinnedBy = pinnedBy
        self.pinnedAt = pinnedAt
        self.sortOrder = sortOrder
        self.expiresAt = expiresAt
    }
}

public struct StickerPackChangedPayload: Decodable, Sendable {
    public let packId: String
    public let visibility: StickerPackVisibility
    public let deleted: Bool
    public let deletedAt: Date?
    public let updatedAt: Date
    public let name: String
    public let description: String?
    public let stickerCount: Int
    public let previewStickers: [StickerPackPreviewSticker]
    public let contentChanged: Bool
}

public struct StickerPackSubscriptionChange: Decodable, Sendable {
    public let packId: String
    public let isSubscribed: Bool
}

public struct StickerPackOrderUpdatePayload: Decodable, Sendable {
    public let order: [StickerPackOrderItem]
    public let subscription: StickerPackSubscriptionChange?

    public init(order: [StickerPackOrderItem], subscription: StickerPackSubscriptionChange? = nil) {
        self.subscription = subscription
        self.order = order
    }
}

public struct FriendRequestReceivedPayload: Decodable, Sendable {
    public let fromUid: Int32

    public init(fromUid: Int32) {
        self.fromUid = fromUid
    }
}

public struct FriendRequestResolvedPayload: Decodable, Sendable {
    public let requestId: String
    public let status: FriendRequestStatus
    public let byUid: Int32

    public init(requestId: String, status: FriendRequestStatus, byUid: Int32) {
        self.requestId = requestId
        self.status = status
        self.byUid = byUid
    }
}

public struct FriendshipRemovedPayload: Decodable, Sendable {
    public let actorUid: Int32

    public init(actorUid: Int32) {
        self.actorUid = actorUid
    }
}

public enum FriendRequestStatus: String, Codable, Sendable {
    case pending, archived, accepted, rejected
}
