import Foundation

public enum PrivacyExceptionKind: String, Codable, CaseIterable, Sendable {
    case presence
    case readReceipts
}

public struct PrivacyException: Codable, Hashable, Identifiable, Sendable {
    public var id: Int32 { user.uid }
    public let user: MemberSummary
    public let share: Bool

    public init(user: MemberSummary, share: Bool) {
        self.user = user
        self.share = share
    }
}

/// The server returns the complete caller-owned list; neither list has a cursor.
public struct PrivacyExceptionsResponse: Codable, Sendable {
    public let exceptions: [PrivacyException]

    public init(exceptions: [PrivacyException]) {
        self.exceptions = exceptions
    }
}

public struct PrivacyFriendsResponse: Decodable, Sendable {
    public struct Friend: Decodable, Sendable {
        public let user: MemberSummary
    }
    public let friends: [Friend]
}
