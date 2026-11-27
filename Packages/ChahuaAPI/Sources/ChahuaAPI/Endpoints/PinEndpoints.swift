import Foundation

public struct ListPinsResponse: Decodable, Sendable {
    public let pins: [PinResponse]

    public init(pins: [PinResponse]) {
        self.pins = pins
    }
}

private struct CreatePinBody: Encodable {
    let messageId: MessageID
}

extension ChahuaClient {
    public func listPins(chatID: String, threadID: String? = nil) async throws -> ListPinsResponse {
        try await send(
            HTTPRequestSpec(method: .get, path: pinPath(chatID: chatID, threadID: threadID)),
            decoding: ListPinsResponse.self
        )
    }

    public func createPin(chatID: String, threadID: String? = nil, messageID: MessageID)
        async throws
        -> PinResponse
    {
        try await send(
            HTTPRequestSpec.json(
                .post, pinPath(chatID: chatID, threadID: threadID),
                body: CreatePinBody(messageId: messageID)),
            decoding: PinResponse.self
        )
    }

    public func deletePin(chatID: String, threadID: String? = nil, pinID: String) async throws {
        try await send(
            HTTPRequestSpec(
                method: .delete, path: pinPath(chatID: chatID, threadID: threadID) + [pinID]))
    }
}

// The server exposes independent collections, not a threadId query on chat pins.
private func pinPath(chatID: String, threadID: String?) -> [String] {
    if let threadID { return ["chats", chatID, "threads", threadID, "pins"] }
    return ["chats", chatID, "pins"]
}
