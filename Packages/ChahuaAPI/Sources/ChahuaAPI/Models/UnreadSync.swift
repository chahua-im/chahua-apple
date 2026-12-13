import Foundation

public struct UnreadCollection: Decodable, Sendable {
    public let category: UnreadCategory
    public let archived: Bool
    public let muted: Bool
    public let unreadMessageCount: Int64
    public let unreadConversationCount: Int64
    public let badgeConversationCount: Int64
    public let hasUnreadMention: Bool
    public let hasUnreadReaction: Bool

    public init(
        category: UnreadCategory, archived: Bool, muted: Bool, unreadMessageCount: Int64,
        unreadConversationCount: Int64, badgeConversationCount: Int64, hasUnreadMention: Bool,
        hasUnreadReaction: Bool
    ) {
        self.category = category
        self.archived = archived
        self.muted = muted
        self.unreadMessageCount = unreadMessageCount
        self.unreadConversationCount = unreadConversationCount
        self.badgeConversationCount = badgeConversationCount
        self.hasUnreadMention = hasUnreadMention
        self.hasUnreadReaction = hasUnreadReaction
    }
}

public struct UnreadSnapshotResponse: Decodable, Sendable {
    @DecimalListRevision private var shared: Int64
    @DecimalListRevision private var personal: Int64
    public var sharedRevision: Int64 { shared }
    public var personalRevision: Int64 { personal }
    public let complete: Bool
    public let nextAfter: ConversationRef?
    /// Account-wide totals appear only on the first page.
    public let collections: [UnreadCollection]?
    public let contributions: [UnreadState]

    private enum CodingKeys: String, CodingKey {
        case complete, nextAfter, collections, contributions
        case shared = "sharedRevision"
        case personal = "personalRevision"
    }

    public init(
        sharedRevision: Int64, personalRevision: Int64, complete: Bool,
        nextAfter: ConversationRef? = nil, collections: [UnreadCollection]? = nil,
        contributions: [UnreadState]
    ) {
        shared = sharedRevision
        personal = personalRevision
        self.complete = complete
        self.nextAfter = nextAfter
        self.collections = collections
        self.contributions = contributions
    }
}

public struct UnreadStatesResponse: Decodable, Sendable {
    @DecimalListRevision private var shared: Int64
    @DecimalListRevision private var personal: Int64
    public var sharedRevision: Int64 { shared }
    public var personalRevision: Int64 { personal }
    public let states: [UnreadState]

    private enum CodingKeys: String, CodingKey {
        case states
        case shared = "sharedRevision"
        case personal = "personalRevision"
    }

    public init(sharedRevision: Int64, personalRevision: Int64, states: [UnreadState]) {
        shared = sharedRevision
        personal = personalRevision
        self.states = states
    }
}

public struct AdvanceReadResponse: Decodable, Sendable {
    public let lastReadMessageId: MessageID?
    /// No eligible message followed the resulting cursor when the server checked.
    public let caughtUp: Bool
    public let personalRevision: Int64

    private enum CodingKeys: String, CodingKey {
        case lastReadMessageId, caughtUp, personalRevision
    }

    public init(lastReadMessageId: MessageID?, caughtUp: Bool, personalRevision: Int64) {
        self.lastReadMessageId = lastReadMessageId
        self.caughtUp = caughtUp
        self.personalRevision = personalRevision
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lastReadMessageId = try container.decode(MessageID?.self, forKey: .lastReadMessageId)
        caughtUp = try container.decode(Bool.self, forKey: .caughtUp)
        personalRevision = try container.decode(DecimalListRevision.self, forKey: .personalRevision)
            .wrappedValue
    }
}

public struct ConversationReadStateChangedPayload: Decodable, Sendable {
    public let change: ReadChange

    public init(change: ReadChange) {
        self.change = change
    }
}

public enum ReadChange: Decodable, Sendable {
    case advanced(conversation: ConversationRef, progress: AdvanceReadResponse)
    case markedUnread(state: UnreadState, personalRevision: Int64)
    case reactionsRead(
        conversation: ConversationRef, reactionsReadAt: Date, hasUnreadReaction: Bool,
        personalRevision: Int64)

    private enum Kind: String, Decodable {
        case advanced, markedUnread, reactionsRead
    }

    private enum CodingKeys: String, CodingKey {
        case kind, state, personalRevision, reactionsReadAt, hasUnreadReaction
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .advanced:
            self = .advanced(
                conversation: try ConversationRef(from: decoder),
                progress: try AdvanceReadResponse(from: decoder))
        case .markedUnread:
            self = .markedUnread(
                state: try container.decode(UnreadState.self, forKey: .state),
                personalRevision: try container.decode(
                    DecimalListRevision.self, forKey: .personalRevision
                ).wrappedValue)
        case .reactionsRead:
            self = .reactionsRead(
                conversation: try ConversationRef(from: decoder),
                reactionsReadAt: try container.decode(Date.self, forKey: .reactionsReadAt),
                hasUnreadReaction: try container.decode(Bool.self, forKey: .hasUnreadReaction),
                personalRevision: try container.decode(
                    DecimalListRevision.self, forKey: .personalRevision
                ).wrappedValue)
        }
    }
}

public struct ReactionChange: Decodable, Sendable {
    public let added: Bool
    /// The original creation time, including when `added` is false.
    public let createdAt: Date

    public init(added: Bool, createdAt: Date) {
        self.added = added
        self.createdAt = createdAt
    }
}
