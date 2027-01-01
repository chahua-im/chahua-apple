import ChahuaMarkdown
import Foundation

/// Full message record returned by chat message endpoints.
///
/// Cache this value by its `id` under its `chatId`. A list or reply
/// preview is represented by `MessagePreview` and must not be treated as a
/// complete message record.
public struct MessageResponse: Codable, Hashable, Sendable {
    /// Stable server message identifier; ascending order is server message order.
    public let id: MessageID
    /// Opaque identifier of the owning chat.
    public let chatId: String
    /// Caller-provided idempotency identifier from the send request.
    public let clientGeneratedId: String
    public let messageType: MessageType
    public let sender: User
    public let createdAt: Date
    public private(set) var isEdited: Bool
    public private(set) var isDeleted: Bool
    public private(set) var hasAttachments: Bool
    public private(set) var attachments: [AttachmentResponse]
    public private(set) var audioPending: Bool?
    public private(set) var reactions: [ReactionSummary]
    /// Missing wire values decode as an empty array.
    public private(set) var mentions: [MentionInfo]
    public private(set) var message: String?
    public private(set) var metadata: MessageMetadataResponse?
    public let replyRootId: String?
    public private(set) var replyToMessage: MessagePreview?
    public private(set) var sticker: MessageStickerResponse?
    public private(set) var threadInfo: ThreadInfo?
    public private(set) var threadTargetPreview: MessagePreview?
    /// Display-only reply count captured from the forwarded source.
    public private(set) var forwardedThreadReplyCount: Int64?
    public private(set) var forwardedFrom: ForwardedFromInfo?
    public private(set) var forwardedBundleId: String?
    public private(set) var forwardedPreview: ForwardedMessagesPreviewResponse?
    public private(set) var systemKind: SystemMessageKind?
    public private(set) var systemLinks: SystemMessageLinks?

    public init(
        id: MessageID, chatId: String, clientGeneratedId: String, messageType: MessageType,
        sender: User, createdAt: Date, isEdited: Bool = false, isDeleted: Bool = false,
        hasAttachments: Bool = false, attachments: [AttachmentResponse] = [],
        reactions: [ReactionSummary] = [], mentions: [MentionInfo] = [], message: String? = nil,
        replyRootId: String? = nil, replyToMessage: MessagePreview? = nil,
        sticker: MessageStickerResponse? = nil, threadInfo: ThreadInfo? = nil,
        forwardedFrom: ForwardedFromInfo? = nil, forwardedBundleId: String? = nil,
        forwardedPreview: ForwardedMessagesPreviewResponse? = nil,
        systemKind: SystemMessageKind? = nil, systemLinks: SystemMessageLinks? = nil,
        metadata: MessageMetadataResponse? = nil, audioPending: Bool? = nil,
        forwardedThreadReplyCount: Int64? = nil, threadTargetPreview: MessagePreview? = nil
    ) {
        self.id = id
        self.chatId = chatId
        self.clientGeneratedId = clientGeneratedId
        self.messageType = messageType
        self.sender = sender
        self.createdAt = createdAt
        self.isEdited = isEdited
        self.isDeleted = isDeleted
        self.hasAttachments = hasAttachments
        self.attachments = attachments
        self.audioPending = audioPending
        self.reactions = reactions
        self.mentions = mentions
        self.message = message
        self.metadata = metadata
        self.replyRootId = replyRootId
        self.replyToMessage = replyToMessage
        self.sticker = sticker
        self.threadInfo = threadInfo
        self.threadTargetPreview = threadTargetPreview
        self.forwardedThreadReplyCount = forwardedThreadReplyCount
        self.forwardedFrom = forwardedFrom
        self.forwardedBundleId = forwardedBundleId
        self.forwardedPreview = forwardedPreview
        self.systemKind = systemKind
        self.systemLinks = systemLinks
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(MessageID.self, forKey: .id)
        chatId = try container.decode(String.self, forKey: .chatId)
        clientGeneratedId = try container.decode(String.self, forKey: .clientGeneratedId)
        messageType = try container.decodeIfPresent(MessageType.self, forKey: .messageType) ?? .text
        sender = try container.decode(User.self, forKey: .sender)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        isEdited = try container.decode(Bool.self, forKey: .isEdited)
        isDeleted = try container.decode(Bool.self, forKey: .isDeleted)
        hasAttachments = try container.decode(Bool.self, forKey: .hasAttachments)
        attachments = try container.decode([AttachmentResponse].self, forKey: .attachments)
        audioPending = try container.decodeIfPresent(Bool.self, forKey: .audioPending)
        reactions = try container.decode([ReactionSummary].self, forKey: .reactions)
        mentions = try container.decodeIfPresent([MentionInfo].self, forKey: .mentions) ?? []
        message = try container.decodeIfPresent(String.self, forKey: .message)
        metadata = try container.decodeIfPresent(MessageMetadataResponse.self, forKey: .metadata)
        replyRootId = try container.decodeIfPresent(String.self, forKey: .replyRootId)
        replyToMessage = try container.decodeIfPresent(MessagePreview.self, forKey: .replyToMessage)
        sticker = try container.decodeIfPresent(MessageStickerResponse.self, forKey: .sticker)
        threadInfo = try container.decodeIfPresent(ThreadInfo.self, forKey: .threadInfo)
        threadTargetPreview = try container.decodeIfPresent(
            MessagePreview.self, forKey: .threadTargetPreview)
        forwardedThreadReplyCount = try container.decodeIfPresent(
            Int64.self, forKey: .forwardedThreadReplyCount)
        forwardedFrom = try container.decodeIfPresent(
            ForwardedFromInfo.self, forKey: .forwardedFrom)
        forwardedBundleId = try container.decodeIfPresent(String.self, forKey: .forwardedBundleId)
        forwardedPreview = try container.decodeIfPresent(
            ForwardedMessagesPreviewResponse.self, forKey: .forwardedPreview)
        systemKind = try container.decodeIfPresent(SystemMessageKind.self, forKey: .systemKind)
        systemLinks = try container.decodeIfPresent(SystemMessageLinks.self, forKey: .systemLinks)
    }

    public var replyPreview: MessagePreview {
        preview(includingFileName: messageType == .file && attachments.count == 1)
    }

    /// Bundle summaries and quotes within a bundle only capture attachment kinds.
    public var compactForwardPreview: MessagePreview {
        preview(includingFileName: false)
    }

    private func preview(includingFileName: Bool) -> MessagePreview {
        MessagePreview(
            id: id, clientGeneratedId: clientGeneratedId, createdAt: createdAt,
            sender: sender, messageType: messageType,
            attachments: isDeleted
                ? []
                : attachments.map {
                    MessagePreviewAttachment(
                        kind: $0.kind, fileName: includingFileName ? $0.fileName : nil)
                },
            mentions: isDeleted ? [] : mentions, isDeleted: isDeleted,
            message: isDeleted ? nil : message,
            sticker: isDeleted ? nil : sticker?.preview,
            forwardedFromName: isDeleted ? nil : forwardedFrom?.sender.name,
            systemKind: isDeleted ? nil : systemKind,
            systemLinks: isDeleted ? nil : systemLinks,
            metadata: isDeleted ? nil : metadata
        )
    }

    /// Broadcasts replace the entire list, but a partial sample cannot disprove
    /// previously known ownership. Never carry counts, reactors or removed emoji forward.
    public func applyingReactionUpdate(_ updates: [ReactionSummary]) -> Self {
        replacingReactions(
            updates.map { update in
                guard update.reactedByMe == nil else { return update }
                var merged = update
                merged.reactedByMe = reactions.first { $0.emoji == update.emoji }?.reactedByMe
                return merged
            })
    }

    public func replacingReactions(_ reactions: [ReactionSummary]) -> Self {
        guard !isDeleted else { return self }
        var copy = self
        copy.reactions = reactions
        return copy
    }

    /// Refreshes media after server processing without reverting reactions or deletion.
    public func replacingAttachments(_ attachments: [AttachmentResponse]) -> Self {
        guard !isDeleted else { return self }
        var copy = self
        copy.attachments = attachments
        copy.hasAttachments = !attachments.isEmpty
        return copy
    }

    public func replacingThreadReplyCount(_ count: Int64) -> Self {
        var copy = self
        copy.threadInfo =
            count > 0
            ? ThreadInfo(
                replyCount: count, activity: threadInfo?.activity, lastReply: threadInfo?.lastReply)
            : nil
        return copy
    }

    public var isThreadNotice: Bool {
        messageType == .system && (systemKind == .threadStarted || systemKind == .threadRevived)
    }

    public func updatingThreadTarget(_ preview: MessagePreview?) -> Self {
        var copy = self
        copy.threadTargetPreview = preview
        return copy
    }

    public func redactedForDeletion() -> Self {
        var copy = self
        copy.isDeleted = true
        copy.message = nil
        copy.metadata = nil
        copy.sticker = nil
        copy.hasAttachments = false
        copy.attachments = []
        copy.audioPending = nil
        copy.reactions = []
        copy.mentions = []
        copy.forwardedFrom = nil
        copy.forwardedBundleId = nil
        copy.forwardedPreview = nil
        copy.forwardedThreadReplyCount = nil
        copy.replyToMessage = nil
        copy.threadTargetPreview = nil
        copy.systemKind = nil
        copy.systemLinks = nil
        return copy
    }

    public func normalizedForRealtime(currentUserID: Int32) -> Self {
        var copy = isDeleted ? redactedForDeletion() : self
        copy.reactions = copy.reactions.map {
            $0.normalizedForRealtime(currentUserID: currentUserID)
        }
        copy.sticker = copy.sticker?.normalizedForRealtime()
        return copy
    }

    public func redactingReplyPreview(messageIDs: Set<MessageID>) -> Self {
        if let target = threadTargetPreview, !target.isDeleted, messageIDs.contains(target.id) {
            return updatingThreadTarget(target.redactedForDeletion())
        }
        guard let preview = replyToMessage, messageIDs.contains(preview.id) else { return self }
        var copy = self
        copy.replyToMessage = preview.redactedForDeletion()
        return copy
    }

    public func removingReplyPreview() -> Self {
        var copy = self
        copy.replyToMessage = nil
        return copy
    }

    public func replacingMessageText(_ text: String, mentionsEveryone: Bool = false) -> Self {
        guard forwardedFrom == nil, messageType != .forwarded, messageType != .placeholder else {
            return self
        }
        var copy = self
        copy.message = text
        if !mentions.isEmpty {
            let targets = Set(PersonalMention.tokens(in: text).map(\.uid))
            copy.mentions.removeAll { !targets.contains($0.uid) }
        }
        // Until the server publishes replacement metadata, old URLs must not keep their cards.
        copy.metadata = mentionsEveryone ? MessageMetadataResponse(mentionsEveryone: true) : nil
        copy.isEdited = true
        return copy
    }

    /// A local display projection only; expiration does not edit or refresh the server record.
    public func projectingExpiredLinkPreviews(at now: Date) -> Self {
        guard let metadata,
            metadata.linkPreviews.contains(where: {
                $0.status == .pending && $0.expiresAt.map { $0 <= now } == true
            })
        else { return self }
        var copy = self
        copy.metadata = MessageMetadataResponse(
            linkPreviews: metadata.linkPreviews.map { $0.projectingExpired(at: now) },
            mentionsEveryone: metadata.mentionsEveryone)
        return copy
    }
}

/// Reduced message projection embedded in chat-list and reply-context responses.
///
/// It carries display context only; fetch `MessageResponse` values for a
/// timeline or cache.
public struct MessagePreview: Codable, Hashable, Sendable {
    public let id: MessageID
    public let clientGeneratedId: String
    public let createdAt: Date
    public let sender: User
    public let messageType: MessageType
    public private(set) var attachments: [MessagePreviewAttachment]
    public private(set) var mentions: [MentionInfo]
    public private(set) var isDeleted: Bool
    public private(set) var message: String?
    public private(set) var sticker: MessagePreviewSticker?
    public private(set) var forwardedFromName: String?
    public private(set) var systemKind: SystemMessageKind?
    public private(set) var systemLinks: SystemMessageLinks?
    public private(set) var metadata: MessageMetadataResponse?

    public init(
        id: MessageID, clientGeneratedId: String, createdAt: Date, sender: User,
        messageType: MessageType, attachments: [MessagePreviewAttachment] = [],
        mentions: [MentionInfo] = [], isDeleted: Bool = false, message: String? = nil,
        sticker: MessagePreviewSticker? = nil, forwardedFromName: String? = nil,
        systemKind: SystemMessageKind? = nil, systemLinks: SystemMessageLinks? = nil,
        metadata: MessageMetadataResponse? = nil
    ) {
        self.id = id
        self.clientGeneratedId = clientGeneratedId
        self.createdAt = createdAt
        self.sender = sender
        self.messageType = messageType
        self.attachments = attachments
        self.mentions = mentions
        self.isDeleted = isDeleted
        self.message = message
        self.sticker = sticker
        self.forwardedFromName = forwardedFromName
        self.systemKind = systemKind
        self.systemLinks = systemLinks
        self.metadata = metadata
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(MessageID.self, forKey: .id)
        clientGeneratedId = try container.decode(String.self, forKey: .clientGeneratedId)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        sender = try container.decode(User.self, forKey: .sender)
        messageType = try container.decodeIfPresent(MessageType.self, forKey: .messageType) ?? .text
        attachments = try container.decode([MessagePreviewAttachment].self, forKey: .attachments)
        mentions = try container.decodeIfPresent([MentionInfo].self, forKey: .mentions) ?? []
        isDeleted = try container.decode(Bool.self, forKey: .isDeleted)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        sticker = try container.decodeIfPresent(MessagePreviewSticker.self, forKey: .sticker)
        forwardedFromName = try container.decodeIfPresent(String.self, forKey: .forwardedFromName)
        systemKind = try container.decodeIfPresent(SystemMessageKind.self, forKey: .systemKind)
        systemLinks = try container.decodeIfPresent(SystemMessageLinks.self, forKey: .systemLinks)
        metadata = try container.decodeIfPresent(MessageMetadataResponse.self, forKey: .metadata)
    }

    public func redactedForDeletion() -> Self {
        var copy = self
        copy.isDeleted = true
        copy.message = nil
        copy.metadata = nil
        copy.sticker = nil
        copy.attachments = []
        copy.mentions = []
        copy.forwardedFromName = nil
        copy.systemKind = nil
        copy.systemLinks = nil
        return copy
    }
}

public struct MessagePreviewAttachment: Codable, Hashable, Sendable {
    public let kind: String
    public let fileName: String?

    public init(kind: String, fileName: String? = nil) {
        self.kind = kind
        self.fileName = fileName
    }
}

public struct MessagePreviewSticker: Codable, Hashable, Sendable {
    public let emoji: String
    public let name: String?

    public init(emoji: String, name: String? = nil) {
        self.emoji = emoji
        self.name = name
    }

    public var caption: String {
        let emoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if emoji.isEmpty { return name }
        return name.isEmpty ? emoji : "\(emoji) \(name)"
    }

    public func summary(label: String) -> String {
        let caption = caption
        return caption.isEmpty ? label : "\(label) \(caption)"
    }
}

public enum AttachmentState: String, Codable, Hashable, Sendable {
    case available
    case unavailable
}

public struct AttachmentResponse: Codable, Hashable, Sendable {
    public let id: String
    public let url: String
    public let kind: String
    public let size: Int64
    public let fileName: String
    public let width: Int32?
    public let height: Int32?
    /// Current server media availability; retained metadata remains useful for placeholders.
    public let state: AttachmentState

    public init(
        id: String, url: String, kind: String, size: Int64, fileName: String,
        width: Int32? = nil, height: Int32? = nil, state: AttachmentState = .available
    ) {
        self.id = id
        self.url = url
        self.kind = kind
        self.size = size
        self.fileName = fileName
        self.width = width
        self.height = height
        self.state = state
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        url = try container.decode(String.self, forKey: .url)
        kind = try container.decode(String.self, forKey: .kind)
        size = try container.decode(Int64.self, forKey: .size)
        fileName = try container.decode(String.self, forKey: .fileName)
        width = try container.decodeIfPresent(Int32.self, forKey: .width)
        height = try container.decodeIfPresent(Int32.self, forKey: .height)
        state =
            container.contains(.state)
            ? try container.decode(AttachmentState.self, forKey: .state) : .available
    }
}

public struct MessageStickerResponse: Codable, Hashable, Sendable {
    public let id: String
    public let emoji: String
    public let createdAt: Date
    /// HTTP supplies recipient preference; realtime hydration cannot establish it.
    public private(set) var isFavorited: Bool?
    public let media: MessageStickerMediaResponse
    public let name: String?
    public var preview: MessagePreviewSticker { .init(emoji: emoji, name: name) }

    public init(
        id: String, emoji: String, createdAt: Date, isFavorited: Bool?,
        media: MessageStickerMediaResponse, name: String? = nil
    ) {
        self.id = id
        self.emoji = emoji
        self.createdAt = createdAt
        self.isFavorited = isFavorited
        self.media = media
        self.name = name
    }

    fileprivate func normalizedForRealtime() -> Self {
        var copy = self
        copy.isFavorited = nil
        return copy
    }
}

public struct MessageStickerMediaResponse: Codable, Hashable, Sendable {
    public let id: String
    public let url: String
    public let contentType: String
    public let size: Int64
    public let width: Int32?
    public let height: Int32?

    public init(
        id: String, url: String, contentType: String, size: Int64, width: Int32? = nil,
        height: Int32? = nil
    ) {
        self.id = id
        self.url = url
        self.contentType = contentType
        self.size = size
        self.width = width
        self.height = height
    }
}

public struct ReactionSummary: Codable, Hashable, Sendable {
    public let emoji: String
    public let count: Int64
    public fileprivate(set) var reactedByMe: Bool?
    public let reactors: [ReactionReactor]?

    /// The server samples reactors. Subtract known matches only, not the unsampled remainder.
    public func excludingReactors(_ hidden: Set<Int32>) -> Self? {
        guard let reactors, reactors.contains(where: { hidden.contains($0.uid) }) else {
            return self
        }
        let visible = reactors.filter { !hidden.contains($0.uid) }
        let remaining = count - Int64(reactors.count - visible.count)
        guard remaining > 0 else { return nil }
        return Self(emoji: emoji, count: remaining, reactedByMe: reactedByMe, reactors: visible)
    }

    public func normalizedForRealtime(currentUserID: Int32) -> Self {
        guard reactedByMe == nil else { return self }
        var copy = self
        if reactors?.contains(where: { $0.uid == currentUserID }) == true {
            copy.reactedByMe = true
        } else if reactors?.count ?? 0 == count {
            copy.reactedByMe = false
        }
        return copy
    }
}

public struct ReactionReactor: Codable, Hashable, Sendable {
    public let uid: Int32
    public let name: String?
    public let avatarUrl: String?
    public let sortIndex: Int32?
}

/// All reactors for each emoji on a message.
public struct ReactionDetailResponse: Codable, Hashable, Sendable {
    public let reactions: [ReactionDetailGroup]

    public init(reactions: [ReactionDetailGroup]) {
        self.reactions = reactions
    }
}

/// The full reactor list for one emoji returned by a reaction-details request.
public struct ReactionDetailGroup: Codable, Hashable, Sendable {
    public let emoji: String
    public let reactors: [ReactionReactor]

    public init(emoji: String, reactors: [ReactionReactor]) {
        self.emoji = emoji
        self.reactors = reactors
    }
}

public struct ThreadInfo: Codable, Hashable, Sendable {
    public let replyCount: Int64
    public let activity: ThreadActivity?
    public let lastReply: MessagePreview?

    public init(
        replyCount: Int64, activity: ThreadActivity? = nil, lastReply: MessagePreview? = nil
    ) {
        self.replyCount = replyCount
        self.activity = activity
        self.lastReply = lastReply
    }
}

/// One message page returned by `GET /chats/{chatID}/messages`.
///
/// Use `olderCursor` and `newerCursor` for new paging code. `nextCursor` and
/// `prevCursor` remain for backend compatibility only.
public struct ListMessagesResponse: Codable, Hashable, Sendable {
    public let messages: [MessageResponse]
    public let olderCursor: MessageID?
    public let newerCursor: MessageID?
    public let nextCursor: MessageID?
    public let prevCursor: MessageID?
    public let membershipMessagePolicy: MembershipMessagePolicy?
    public let chatSettings: ChatSettings?

    public init(
        messages: [MessageResponse], olderCursor: MessageID? = nil, newerCursor: MessageID? = nil,
        nextCursor: MessageID? = nil, prevCursor: MessageID? = nil,
        membershipMessagePolicy: MembershipMessagePolicy? = nil, chatSettings: ChatSettings? = nil
    ) {
        self.messages = messages
        self.olderCursor = olderCursor
        self.newerCursor = newerCursor
        self.nextCursor = nextCursor
        self.prevCursor = prevCursor
        self.membershipMessagePolicy = membershipMessagePolicy
        self.chatSettings = chatSettings
    }
}

/// One result page returned by `GET /chats/{chatID}/messages/search`.
///
/// `messages` keep the requested search order, not timeline order. `nextOffset`
/// is the `offset` for the following page, or `nil` when no further page exists.
public struct SearchMessagesResponse: Codable, Hashable, Sendable {
    public let messages: [MessageResponse]
    public let nextOffset: Int?

    public init(messages: [MessageResponse], nextOffset: Int?) {
        self.messages = messages
        self.nextOffset = nextOffset
    }
}

/// JSON body accepted by `POST /chats/{chatID}/messages`.
///
/// `messageType` and `clientGeneratedId` are always encoded. Empty
/// `attachmentIds` are omitted; all other optional fields are emitted only when
/// non-`nil`.
public struct CreateMessageBody: Codable, Hashable, Sendable {
    public var messageType: MessageType
    public var clientGeneratedId: String
    public var message: String?
    public var attachmentIds: [String]
    public var replyToId: MessageID?
    public var stickerId: String?
    public var metadata: MessageMetadataInput?

    public init(
        messageType: MessageType,
        clientGeneratedId: String,
        message: String? = nil,
        attachmentIds: [String] = [],
        replyToId: MessageID? = nil,
        stickerId: String? = nil,
        metadata: MessageMetadataInput? = nil
    ) {
        self.messageType = messageType
        self.clientGeneratedId = clientGeneratedId
        self.message = message
        self.attachmentIds = attachmentIds
        self.replyToId = replyToId
        self.stickerId = stickerId
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case messageType
        case clientGeneratedId
        case message
        case attachmentIds
        case replyToId
        case stickerId
        case metadata
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        messageType = try container.decode(MessageType.self, forKey: .messageType)
        clientGeneratedId = try container.decode(String.self, forKey: .clientGeneratedId)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        attachmentIds =
            container.contains(.attachmentIds)
            ? try container.decode([String].self, forKey: .attachmentIds) : []
        replyToId = try container.decodeIfPresent(MessageID.self, forKey: .replyToId)
        stickerId = try container.decodeIfPresent(String.self, forKey: .stickerId)
        metadata = try container.decodeIfPresent(MessageMetadataInput.self, forKey: .metadata)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(messageType, forKey: .messageType)
        try container.encode(clientGeneratedId, forKey: .clientGeneratedId)
        try container.encodeIfPresent(message, forKey: .message)
        if !attachmentIds.isEmpty {
            try container.encode(attachmentIds, forKey: .attachmentIds)
        }
        try container.encodeIfPresent(replyToId, forKey: .replyToId)
        try container.encodeIfPresent(stickerId, forKey: .stickerId)
        try container.encodeIfPresent(metadata, forKey: .metadata)
    }
}
