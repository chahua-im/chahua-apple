import Foundation

public struct ForwardedFromInfo: Codable, Hashable, Sendable {
    public let sender: User
    public let originalChatId: String
    public let originalMessageId: MessageID
    public let originalReplyTo: MessagePreview?

    public init(
        sender: User, originalChatId: String, originalMessageId: MessageID,
        originalReplyTo: MessagePreview? = nil
    ) {
        self.sender = sender
        self.originalChatId = originalChatId
        self.originalMessageId = originalMessageId
        self.originalReplyTo = originalReplyTo
    }
}

/// A confirmed forward is one server operation, including single-message forwards.
public struct SendForwardParams: Codable, Hashable, Sendable {
    public let clientGeneratedId: String
    public let chatId: String
    public let threadId: String?
    public let sourceChatId: String
    public let messageIds: [MessageID]
    public let confirmedPlaceholders: [String: String]

    public init(
        clientGeneratedId: String, chatId: String, threadId: String? = nil,
        sourceChatId: String, messageIds: [MessageID],
        confirmedPlaceholders: [String: String] = [:]
    ) {
        self.clientGeneratedId = clientGeneratedId
        self.chatId = chatId
        self.threadId = threadId
        self.sourceChatId = sourceChatId
        self.messageIds = messageIds
        self.confirmedPlaceholders = confirmedPlaceholders
    }
}

public struct SendForwardResponse: Codable, Hashable, Sendable {
    /// Replays can omit the message, including after its deletion.
    public let message: MessageResponse?
    public let messageId: MessageID

    public init(message: MessageResponse? = nil, messageId: MessageID) {
        self.message = message
        self.messageId = messageId
    }
}

public struct ForwardMessageBody: Codable, Hashable, Sendable {
    public let sourceChatId: String
    public let clientGeneratedId: String
    public let threadId: String?
    public let allowPlaceholders: Bool

    public init(
        sourceChatId: String, clientGeneratedId: String, threadId: String? = nil,
        allowPlaceholders: Bool = false
    ) {
        self.sourceChatId = sourceChatId
        self.clientGeneratedId = clientGeneratedId
        self.threadId = threadId
        self.allowPlaceholders = allowPlaceholders
    }
}

public struct ForwardMessagesBody: Codable, Hashable, Sendable {
    public let sourceChatId: String
    public let messageIds: [MessageID]
    public let clientGeneratedId: String
    public let threadId: String?
    public let allowPlaceholders: Bool

    public init(
        sourceChatId: String, messageIds: [MessageID], clientGeneratedId: String,
        threadId: String? = nil, allowPlaceholders: Bool = false
    ) {
        self.sourceChatId = sourceChatId
        self.messageIds = messageIds
        self.clientGeneratedId = clientGeneratedId
        self.threadId = threadId
        self.allowPlaceholders = allowPlaceholders
    }
}

public struct ForwardedMessagesPreviewResponse: Codable, Hashable, Sendable {
    public let total: Int
    public let containsForwardedMessages: Bool
    public let messages: [ForwardedMessagePreviewResponse]

    public init(
        total: Int, containsForwardedMessages: Bool, messages: [ForwardedMessagePreviewResponse]
    ) {
        self.total = total
        self.containsForwardedMessages = containsForwardedMessages
        self.messages = messages
    }
}

public struct ForwardedMessagePreviewResponse: Codable, Hashable, Sendable {
    public let originalMessageId: MessageID
    public let originalChatId: String
    public let message: String?
    public let messageType: MessageType
    public let sender: User
    public let originalCreatedAt: Date
    public let attachments: [MessagePreviewAttachment]
    public let sticker: MessagePreviewSticker?
    public let mentions: [MentionInfo]
    public let metadata: MessageMetadataResponse?
    public let forwardedThreadReplyCount: Int64?

    public init(
        originalMessageId: MessageID, originalChatId: String, message: String?,
        messageType: MessageType, sender: User, originalCreatedAt: Date,
        attachments: [MessagePreviewAttachment] = [], sticker: MessagePreviewSticker? = nil,
        mentions: [MentionInfo] = [], metadata: MessageMetadataResponse? = nil,
        forwardedThreadReplyCount: Int64? = nil
    ) {
        self.originalMessageId = originalMessageId
        self.originalChatId = originalChatId
        self.message = message
        self.messageType = messageType
        self.sender = sender
        self.originalCreatedAt = originalCreatedAt
        self.attachments = attachments
        self.sticker = sticker
        self.mentions = mentions
        self.metadata = metadata
        self.forwardedThreadReplyCount = forwardedThreadReplyCount
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        originalMessageId = try c.decode(MessageID.self, forKey: .originalMessageId)
        originalChatId = try c.decode(String.self, forKey: .originalChatId)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        messageType = try c.decodeIfPresent(MessageType.self, forKey: .messageType) ?? .text
        sender = try c.decode(User.self, forKey: .sender)
        originalCreatedAt = try c.decode(Date.self, forKey: .originalCreatedAt)
        attachments = try c.decode([MessagePreviewAttachment].self, forKey: .attachments)
        sticker = try c.decodeIfPresent(MessagePreviewSticker.self, forKey: .sticker)
        mentions = try c.decodeIfPresent([MentionInfo].self, forKey: .mentions) ?? []
        metadata = try c.decodeIfPresent(MessageMetadataResponse.self, forKey: .metadata)
        forwardedThreadReplyCount = try c.decodeIfPresent(
            Int64.self, forKey: .forwardedThreadReplyCount)
    }

    public var replyPreview: MessagePreview {
        MessagePreview(
            id: originalMessageId, clientGeneratedId: "captured-\(originalMessageId)",
            createdAt: originalCreatedAt, sender: sender, messageType: messageType,
            attachments: attachments, mentions: mentions, message: message, sticker: sticker,
            metadata: metadata)
    }
}

public enum ForwardedReplyResponse: Codable, Hashable, Sendable {
    case redacted
    case `internal`(originalMessageId: MessageID, preview: ForwardedMessagePreviewResponse)
    case external(MessagePreview)

    private enum CodingKeys: String, CodingKey {
        case kind, originalMessageId, preview, externalPreview
    }
    private enum Kind: String, Codable { case redacted, `internal` }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .redacted:
            if let preview = try c.decodeIfPresent(MessagePreview.self, forKey: .externalPreview) {
                self = .external(preview)
            } else {
                self = .redacted
            }
        case .internal:
            self = .internal(
                originalMessageId: try c.decode(MessageID.self, forKey: .originalMessageId),
                preview: try c.decode(ForwardedMessagePreviewResponse.self, forKey: .preview))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .redacted: try c.encode(Kind.redacted, forKey: .kind)
        case .external(let preview):
            try c.encode(Kind.redacted, forKey: .kind)
            try c.encode(preview, forKey: .externalPreview)
        case .internal(let id, let preview):
            try c.encode(Kind.internal, forKey: .kind)
            try c.encode(id, forKey: .originalMessageId)
            try c.encode(preview, forKey: .preview)
        }
    }
}

public struct ForwardedMessagesResponse: Codable, Hashable, Sendable {
    public let total: Int
    public let messages: [ForwardedMessageResponse]

    public init(total: Int, messages: [ForwardedMessageResponse]) {
        self.total = total
        self.messages = messages
    }
}

public struct ForwardedMessageResponse: Codable, Hashable, Sendable {
    public let originalMessageId: MessageID
    public let originalChatId: String
    public let message: String?
    public let messageType: MessageType
    public let sender: User
    public let originalCreatedAt: Date
    public let sticker: MessageStickerResponse?
    public let reply: ForwardedReplyResponse?
    public let attachments: [AttachmentResponse]
    public let mentions: [MentionInfo]
    public let forwardedBundleId: String?
    public let forwardedPreview: ForwardedMessagesPreviewResponse?
    public let metadata: MessageMetadataResponse?
    public let forwardedThreadReplyCount: Int64?

    public init(
        originalMessageId: MessageID, originalChatId: String, message: String?,
        messageType: MessageType, sender: User, originalCreatedAt: Date,
        sticker: MessageStickerResponse? = nil, reply: ForwardedReplyResponse? = nil,
        attachments: [AttachmentResponse] = [], mentions: [MentionInfo] = [],
        forwardedBundleId: String? = nil, forwardedPreview: ForwardedMessagesPreviewResponse? = nil,
        metadata: MessageMetadataResponse? = nil, forwardedThreadReplyCount: Int64? = nil
    ) {
        self.originalMessageId = originalMessageId
        self.originalChatId = originalChatId
        self.message = message
        self.messageType = messageType
        self.sender = sender
        self.originalCreatedAt = originalCreatedAt
        self.sticker = sticker
        self.reply = reply
        self.attachments = attachments
        self.mentions = mentions
        self.forwardedBundleId = forwardedBundleId
        self.forwardedPreview = forwardedPreview
        self.metadata = metadata
        self.forwardedThreadReplyCount = forwardedThreadReplyCount
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        originalMessageId = try c.decode(MessageID.self, forKey: .originalMessageId)
        originalChatId = try c.decode(String.self, forKey: .originalChatId)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        messageType = try c.decodeIfPresent(MessageType.self, forKey: .messageType) ?? .text
        sender = try c.decode(User.self, forKey: .sender)
        originalCreatedAt = try c.decode(Date.self, forKey: .originalCreatedAt)
        sticker = try c.decodeIfPresent(MessageStickerResponse.self, forKey: .sticker)
        reply = try c.decodeIfPresent(ForwardedReplyResponse.self, forKey: .reply)
        attachments = try c.decode([AttachmentResponse].self, forKey: .attachments)
        mentions = try c.decodeIfPresent([MentionInfo].self, forKey: .mentions) ?? []
        forwardedBundleId = try c.decodeIfPresent(String.self, forKey: .forwardedBundleId)
        forwardedPreview = try c.decodeIfPresent(
            ForwardedMessagesPreviewResponse.self, forKey: .forwardedPreview)
        metadata = try c.decodeIfPresent(MessageMetadataResponse.self, forKey: .metadata)
        forwardedThreadReplyCount = try c.decodeIfPresent(
            Int64.self, forKey: .forwardedThreadReplyCount)
    }

    /// A captured value only: never resolves or refreshes the original live message.
    public var timelineMessage: MessageResponse {
        let replyPreview: MessagePreview?
        switch reply {
        case .internal(_, let preview): replyPreview = preview.replyPreview
        case .external(let preview): replyPreview = preview
        case .redacted, nil: replyPreview = nil
        }
        return MessageResponse(
            id: originalMessageId, chatId: originalChatId,
            clientGeneratedId: "captured-\(originalMessageId)", messageType: messageType,
            sender: sender, createdAt: originalCreatedAt, hasAttachments: !attachments.isEmpty,
            attachments: attachments, mentions: mentions, message: message,
            replyToMessage: replyPreview, sticker: sticker, forwardedBundleId: forwardedBundleId,
            forwardedPreview: forwardedPreview, metadata: metadata,
            forwardedThreadReplyCount: forwardedThreadReplyCount)
    }
}
