import Foundation

public enum InviteRequirement: Codable, Hashable, Sendable {
    case chatMembership(chatId: String)
    case minimumReadAccess(minimum: Int)
    case medals(medalIds: [Int32])
    case allOf(rules: [InviteRequirement])
    case anyOf(rules: [InviteRequirement])

    private enum CodingKeys: CodingKey { case type, rules, chatId, minimum, medalIds }
    private enum Kind: String, Codable {
        case chatMembership, minimumReadAccess, medals, allOf, anyOf
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(Kind.self, forKey: .type) {
        case .chatMembership:
            self = .chatMembership(chatId: try fields.decode(String.self, forKey: .chatId))
        case .minimumReadAccess:
            self = .minimumReadAccess(minimum: try fields.decode(Int.self, forKey: .minimum))
        case .medals: self = .medals(medalIds: try fields.decode([Int32].self, forKey: .medalIds))
        case .allOf: self = .allOf(rules: try fields.decode([Self].self, forKey: .rules))
        case .anyOf: self = .anyOf(rules: try fields.decode([Self].self, forKey: .rules))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .chatMembership(let id):
            try fields.encode(Kind.chatMembership, forKey: .type)
            try fields.encode(id, forKey: .chatId)
        case .minimumReadAccess(let minimum):
            try fields.encode(Kind.minimumReadAccess, forKey: .type)
            try fields.encode(minimum, forKey: .minimum)
        case .medals(let ids):
            try fields.encode(Kind.medals, forKey: .type)
            try fields.encode(ids, forKey: .medalIds)
        case .allOf(let rules):
            try fields.encode(Kind.allOf, forKey: .type)
            try fields.encode(rules, forKey: .rules)
        case .anyOf(let rules):
            try fields.encode(Kind.anyOf, forKey: .type)
            try fields.encode(rules, forKey: .rules)
        }
    }
}

public struct InviteMedal: Decodable, Identifiable, Sendable {
    public let id: Int32
    public let name: String
}

public struct InviteReadAccessGroup: Decodable, Identifiable, Sendable {
    public let id: Int32
    public let name: String
    public let readAccess: Int
    public let chatGroupColor: String?
    public let chatGroupColorDark: String?
}

public struct GroupInviteCard: Decodable, Sendable {
    public let name: String
    public let description: String?
    public let avatar: String?
    public let expiresAt: Date?
}

public enum InviteJoinRequestStatus: String, Codable, Sendable {
    case pending, approved, rejected, cancelled, joined
}

public enum InviteJoinRequestDecision: String, Encodable, Sendable {
    case approve, reject
}

public struct InviteJoinRequest: Decodable, Identifiable, Sendable {
    public let id: String
    public let inviteId: String
    public let chatId: String
    public let applicantUid: Int32
    public let applicantName: String?
    public let applicantAvatarUrl: String?
    public let verificationQuestion: String?
    public let verificationMessage: String?
    public let status: InviteJoinRequestStatus
    public let createdAt: Date
    public let resolvedAt: Date?
    public let reviewerUid: Int32?
}

public struct InviteJoinRequestsPage: Decodable, Sendable {
    public let requests: [InviteJoinRequest]
    public let nextCursor: String?
}

public struct PendingInviteChat: Decodable, Identifiable, Sendable {
    public var id: String { chatId }
    public let chatId: String
    public let chatName: String
    public let count: Int
}
