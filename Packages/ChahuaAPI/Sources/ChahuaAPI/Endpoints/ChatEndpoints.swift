import Foundation

public struct SearchChatsResponse: Decodable, Sendable {
    public struct Item: Decodable, Sendable {
        public let chatId: String
        public let kind: ChatKind
        public let name: String?
        public let archived: Bool
    }

    public let items: [Item]
}

/// Query fields accepted by `GET /chats`.
///
/// `after` is the opaque cursor from `ListChatsResponse.nextCursor`. Set
/// `archived` to `false` for active chats or `true` for archived chats; omit it
/// only when the server default is intended.
public struct ListChatsQuery: Sendable, Equatable {
    /// Maximum number of chats in the returned page.
    public var limit: Int64?
    /// Opaque cursor identifying the page boundary.
    public var after: String?
    /// Whether to return archived rather than active chats.
    public var archived: Bool?
    /// Restricts the page to one visible chat while retaining the archive filter.
    public var chatId: String?

    public init(
        limit: Int64? = nil, after: String? = nil, archived: Bool? = nil, chatId: String? = nil
    ) {
        self.limit = limit
        self.after = after
        self.archived = archived
        self.chatId = chatId
    }

    var queryItems: [URLQueryItem] {
        [
            limit.map { URLQueryItem(name: "limit", value: String($0)) },
            after.map { URLQueryItem(name: "after", value: $0) },
            archived.map { URLQueryItem(name: "archived", value: String($0)) },
            chatId.map { URLQueryItem(name: "chatId", value: $0) },
        ].compactMap { $0 }
    }
}

/// Query fields accepted by `GET /group/{chatID}/members`.
public struct ListMembersQuery: Sendable, Equatable {
    public var q: String?
    /// The server supports `autocomplete` and `submitted` search modes.
    public var mode: String
    public var limit: Int
    /// Member UID returned as `ListMembersResponse.nextCursor`.
    public var after: Int32?

    public init(
        q: String? = nil, mode: String = "autocomplete", limit: Int = 8, after: Int32? = nil
    ) {
        self.q = q
        self.mode = mode
        self.limit = limit
        self.after = after
    }

    var queryItems: [URLQueryItem] {
        [
            q.map { URLQueryItem(name: "q", value: $0) },
            URLQueryItem(name: "mode", value: mode),
            URLQueryItem(name: "limit", value: String(limit)),
            after.map { URLQueryItem(name: "after", value: String($0)) },
        ].compactMap { $0 }
    }
}

/// Omit the scope entirely to keep the removed member’s messages.
public enum MemberMessageRecall: String, Sendable {
    case last24Hours = "last24h"
    case all
}

private struct UpdateGroupMemberRoleBody: Encodable {
    let role: GroupRole
}

extension ChahuaClient {
    public func updateGroupSpeakingMode(chatID: String, speakingMode: SpeakingMode) async throws
        -> GroupSpeakingModeResponse
    {
        try await send(
            HTTPRequestSpec.json(
                .put, ["group", chatID, "speaking-mode"],
                body: UpdateSpeakingModeBody(speakingMode: speakingMode)),
            decoding: GroupSpeakingModeResponse.self)
    }

    public func updateMemberSpeakingMode(chatID: String, uid: Int32, speakingMode: SpeakingMode)
        async throws -> MemberSpeakingModeResponse
    {
        try await send(
            HTTPRequestSpec.json(
                .put, ["group", chatID, "members", String(uid), "speaking-mode"],
                body: UpdateSpeakingModeBody(speakingMode: speakingMode)),
            decoding: MemberSpeakingModeResponse.self)
    }

    public func updateChatSettings(_ body: UpdateChatSettingsBody) async throws -> ChatSettings {
        try await send(
            HTTPRequestSpec.json(.put, ["users", "me", "chat-settings"], body: body),
            decoding: ChatSettings.self)
    }

    public func chatReadState(chatID: String) async throws -> ReadStateResponse {
        try await send(
            HTTPRequestSpec(method: .get, path: ["chats", chatID, "unread"]),
            decoding: ReadStateResponse.self
        )
    }

    /// Reads the authenticated user's individual presence sharing policy.
    public func presenceSettings() async throws -> PresenceSettingsResponse {
        try await send(
            HTTPRequestSpec(method: .get, path: ["me", "presence-settings"]),
            decoding: PresenceSettingsResponse.self
        )
    }

    /// Saves the policy; callers should invalidate individual presence only after success.
    public func updatePresenceSettings(visibility: PresenceVisibility) async throws
        -> PresenceSettingsResponse
    {
        try await send(
            HTTPRequestSpec.json(
                .put, ["me", "presence-settings"],
                body: PresenceSettingsResponse(visibility: visibility)),
            decoding: PresenceSettingsResponse.self
        )
    }

    public func friendPresenceSettings(peerUID: Int32) async throws
        -> FriendPresenceSettingsResponse
    {
        try await send(
            HTTPRequestSpec(method: .get, path: ["friends", String(peerUID), "presence-settings"]),
            decoding: FriendPresenceSettingsResponse.self)
    }

    public func updateFriendPresenceSettings(peerUID: Int32, override: FriendPresenceOverride)
        async throws -> FriendPresenceSettingsResponse
    {
        try await send(
            HTTPRequestSpec.json(
                .put, ["friends", String(peerUID), "presence-settings"],
                body: FriendPresenceSettingsResponse(override: override)),
            decoding: FriendPresenceSettingsResponse.self)
    }

    public func markChatUnread(chatID: String) async throws -> ReadStateResponse {
        try await send(
            HTTPRequestSpec(method: .post, path: ["chats", chatID, "unread"]),
            decoding: ReadStateResponse.self
        )
    }

    public func archiveChat(chatID: String) async throws {
        try await send(HTTPRequestSpec(method: .put, path: ["chats", chatID, "archive"]))
    }

    public func unarchiveChat(chatID: String) async throws {
        try await send(HTTPRequestSpec(method: .delete, path: ["chats", chatID, "archive"]))
    }

    /// Fetches one server-ordered chat page with authenticated `GET /chats`.
    ///
    /// The client sends `limit`, `after`, and `archived` only when the
    /// corresponding `ListChatsQuery` fields are non-`nil`.
    public func listChats(query: ListChatsQuery) async throws -> ListChatsResponse {
        try await send(
            HTTPRequestSpec(
                method: .get, path: ["chats"], query: query.queryItems, interactivePage: true),
            decoding: ListChatsResponse.self
        )
    }

    public func searchChats(query: String?) async throws -> SearchChatsResponse {
        try await send(
            HTTPRequestSpec(
                method: .get, path: ["chats", "search"],
                query: query.map { [URLQueryItem(name: "q", value: $0)] } ?? []),
            decoding: SearchChatsResponse.self)
    }

    public func conversationDifference(cursor: String?) async throws -> ConversationDifference {
        try await send(
            HTTPRequestSpec(
                method: .get, path: ["chats", "difference"],
                query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [],
                interactivePage: true),
            decoding: ConversationDifference.self
        )
    }

    public func getEntries(conversations: [ConversationRef]) async throws -> ConversationEntries {
        var request = try HTTPRequestSpec.json(
            .post, ["chats", "entries"], body: ConversationSelection(conversations: conversations))
        request.interactivePage = true
        return try await send(request, decoding: ConversationEntries.self)
    }

    public func getUnreadSnapshot(limit: Int? = nil, after: ConversationRef? = nil) async throws
        -> UnreadSnapshotResponse
    {
        struct Page: Encodable {
            let limit: Int?
            let after: ConversationRef?
        }
        var request = try HTTPRequestSpec.json(
            .post, ["chats", "unread-snapshot"], body: Page(limit: limit, after: after))
        request.interactivePage = true
        return try await send(request, decoding: UnreadSnapshotResponse.self)
    }

    public func getUnreadStates(conversations: [ConversationRef]) async throws
        -> UnreadStatesResponse
    {
        try await send(
            HTTPRequestSpec.json(
                .post, ["chats", "unread-states"],
                body: ConversationSelection(conversations: conversations)),
            decoding: UnreadStatesResponse.self)
    }

    public func advanceRead(conversation: ConversationRef, messageID: MessageID) async throws
        -> AdvanceReadResponse
    {
        struct Progress: Encodable {
            let chatId: String
            let threadId: MessageID?
            let messageId: MessageID
        }
        return try await send(
            HTTPRequestSpec.json(
                .post, ["chats", "advance-read"],
                body: Progress(
                    chatId: conversation.chatId, threadId: conversation.threadId,
                    messageId: messageID)),
            decoding: AdvanceReadResponse.self)
    }

    private struct ConversationSelection: Encodable {
        let conversations: [ConversationRef]
    }

    public func groupInfo(chatID: String) async throws -> GroupInfoResponse {
        try await send(
            HTTPRequestSpec(method: .get, path: ["group", chatID], capturesRetryAfter: true),
            decoding: GroupInfoResponse.self
        )
    }

    public func listMembers(chatID: String, query: ListMembersQuery) async throws
        -> ListMembersResponse
    {
        try await send(
            HTTPRequestSpec(
                method: .get, path: ["group", chatID, "members"], query: query.queryItems),
            decoding: ListMembersResponse.self
        )
    }

    public func updateGroupMemberRole(chatID: String, uid: Int32, role: GroupRole) async throws
        -> MemberResponse
    {
        try await send(
            HTTPRequestSpec.json(
                .patch, ["group", chatID, "members", String(uid)],
                body: UpdateGroupMemberRoleBody(role: role)),
            decoding: MemberResponse.self
        )
    }

    public func removeGroupMember(chatID: String, uid: Int32, deleteMessages: MemberMessageRecall?)
        async throws
    {
        let query =
            deleteMessages.map { [URLQueryItem(name: "deleteMessages", value: $0.rawValue)] } ?? []
        try await send(
            HTTPRequestSpec(
                method: .delete, path: ["group", chatID, "members", String(uid)], query: query))
    }

    public func friendRelationship(peerUID: Int32) async throws -> FriendRelationshipResponse {
        try await send(
            HTTPRequestSpec(
                method: .get, path: ["friends", String(peerUID)], capturesRetryAfter: true),
            decoding: FriendRelationshipResponse.self
        )
    }
}
