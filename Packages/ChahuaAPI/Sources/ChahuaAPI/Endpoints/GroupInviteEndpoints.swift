import Foundation

extension GroupAPIClient {
    public func groupInviteCard(code: String) async throws -> GroupInviteCard {
        throw APIError.unavailable
    }
    public func inviteMedals(chatID: String) async throws -> [InviteMedal] {
        throw APIError.unavailable
    }
    public func inviteReadAccessGroups(chatID: String) async throws -> [InviteReadAccessGroup] {
        throw APIError.unavailable
    }
    public func applyForGroupInvite(code: String, verificationMessage: String?) async throws
        -> InviteJoinRequest
    { throw APIError.unavailable }
    public func myInviteJoinRequest(chatID: String) async throws -> InviteJoinRequest? {
        throw APIError.unavailable
    }
    public func listInviteJoinRequests(chatID: String, after: String?) async throws
        -> InviteJoinRequestsPage
    { throw APIError.unavailable }
    public func pendingInviteChats() async throws -> [PendingInviteChat] {
        throw APIError.unavailable
    }
    public func decideInviteJoinRequest(id: String, decision: InviteJoinRequestDecision)
        async throws -> InviteJoinRequest
    { throw APIError.unavailable }
}

private struct MedalCatalog: Decodable { let medals: [InviteMedal] }
private struct ReadAccessGroups: Decodable { let groups: [InviteReadAccessGroup] }
private struct JoinRequestApplication: Encodable {
    let code: String
    let verificationMessage: String?
}
private struct MyJoinRequest: Decodable { let request: InviteJoinRequest? }
private struct PendingInviteChats: Decodable { let chats: [PendingInviteChat] }
private struct JoinRequestReview: Encodable { let decision: InviteJoinRequestDecision }

extension ChahuaClient {
    public func inviteMedals(chatID: String) async throws -> [InviteMedal] {
        try await send(
            HTTPRequestSpec(
                method: .get, path: ["invites", "medal-catalog"],
                query: [URLQueryItem(name: "chatId", value: chatID)]), decoding: MedalCatalog.self
        ).medals
    }

    public func inviteReadAccessGroups(chatID: String) async throws -> [InviteReadAccessGroup] {
        try await send(
            HTTPRequestSpec(
                method: .get, path: ["invites", "read-access-groups"],
                query: [URLQueryItem(name: "chatId", value: chatID)]),
            decoding: ReadAccessGroups.self
        ).groups
    }

    public func applyForGroupInvite(code: String, verificationMessage: String?) async throws
        -> InviteJoinRequest
    {
        try await send(
            HTTPRequestSpec.json(
                .post, ["invites", "join-requests"],
                body: JoinRequestApplication(code: code, verificationMessage: verificationMessage)),
            decoding: InviteJoinRequest.self)
    }

    public func myInviteJoinRequest(chatID: String) async throws -> InviteJoinRequest? {
        try await send(
            HTTPRequestSpec(
                method: .get, path: ["invites", "join-requests", "mine"],
                query: [URLQueryItem(name: "chatId", value: chatID)]), decoding: MyJoinRequest.self
        ).request
    }

    public func listInviteJoinRequests(chatID: String, after: String?) async throws
        -> InviteJoinRequestsPage
    {
        var query = [
            URLQueryItem(name: "chatId", value: chatID), URLQueryItem(name: "limit", value: "30"),
        ]
        if let after { query.append(URLQueryItem(name: "after", value: after)) }
        return try await send(
            HTTPRequestSpec(method: .get, path: ["invites", "join-requests"], query: query),
            decoding: InviteJoinRequestsPage.self)
    }

    public func pendingInviteChats() async throws -> [PendingInviteChat] {
        try await send(
            HTTPRequestSpec(method: .get, path: ["invites", "join-requests", "chats"]),
            decoding: PendingInviteChats.self
        ).chats
    }

    public func decideInviteJoinRequest(id: String, decision: InviteJoinRequestDecision)
        async throws -> InviteJoinRequest
    {
        try await send(
            HTTPRequestSpec.json(
                .post, ["invites", "join-requests", id, "decision"],
                body: JoinRequestReview(decision: decision)), decoding: InviteJoinRequest.self)
    }
}
