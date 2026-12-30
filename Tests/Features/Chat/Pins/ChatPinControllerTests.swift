import ChahuaAPI
import Foundation
import XCTest

@testable import chahua_apple

@MainActor
final class ChatPinControllerTests: XCTestCase {
    private let mainScope = ConversationKey(chatID: "chat")
    func testOrderSurvivesDelayedListAndAdd() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let first = try pin("first", second: 1)
        let second = try pin("second", second: 2)
        let load = Task { await controller.load(chatID: "chat") }
        await api.waitForRequests(1)
        controller.applyRealtimeEvent(
            .pinsReordered(.init(chatId: "chat", pinIds: [first.id, second.id])))
        await api.finishList(0, with: .success(.init(pins: [second])))
        await load.value
        controller.applyRealtimeEvent(addedEvent(first))
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [first.id, second.id])
    }

    func testLateEchoForOldPinCannotRemoveRepinnedMessage() throws {
        let controller = ChatPinController(apiClient: HeldPinAPI(), onInvalidToken: {})
        let old = try pin("message", second: 1)
        let replacement = PinResponse(
            id: "replacement", chatId: old.chatId, message: old.message, pinnedBy: 1,
            pinnedAt: Date())
        let removal = RealtimeServerEvent.pinRemoved(
            .init(chatId: old.chatId, pinId: old.id, messageId: old.message.id))
        controller.applyRealtimeEvent(addedEvent(old))
        controller.applyRealtimeEvent(removal)
        controller.applyRealtimeEvent(addedEvent(replacement))
        controller.applyRealtimeEvent(addedEvent(old))
        controller.applyRealtimeEvent(removal)
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [replacement.id])
    }

    func testInflightListReplaysAddsRemovalsEditsAndBulkDeletion() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let edited = try pin("edit", second: 1)
        let removed = try pin("remove", second: 2)
        let deleted = try pin("delete", second: 3)
        let added = try pin("add", second: 4)
        let load = Task { await controller.load(chatID: "chat") }
        await api.waitForRequests(1)
        controller.applyRealtimeEvent(
            .messageUpdated(edited.message.replacingMessageText("new preview")))
        controller.applyRealtimeEvent(
            .pinRemoved(.init(chatId: "chat", pinId: removed.id, messageId: removed.message.id)))
        controller.applyRealtimeEvent(
            .messagesBulkDeleted(.init(chatId: "chat", messageIds: [deleted.message.id])))
        controller.applyRealtimeEvent(addedEvent(added))
        await api.finishList(0, with: .success(.init(pins: [edited, removed, deleted])))
        await load.value

        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [added.id, edited.id])
        XCTAssertEqual(controller.pinsByScope[mainScope]?.last?.message.message, "new preview")
        controller.applyRealtimeEvent(addedEvent(removed))
        controller.applyRealtimeEvent(addedEvent(deleted))
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [added.id, edited.id])
    }

    func testSuccessfulMutationsWinOverInflightListWithoutWebsocket() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let old = try pin("old", second: 1)
        let new = try pin("new", second: 2)
        controller.applyRealtimeEvent(addedEvent(old))
        let load = Task { await controller.load(chatID: "chat") }
        await api.waitForRequests(1)
        let add = Task { await controller.pin(new.message) }
        await api.waitForRequests(2)
        await controller.pin(new.message)
        await api.finishCreate(1, with: .success(new))
        await add.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [new.id, old.id])
        let remove = Task { await controller.unpin(old) }
        await api.waitForRequests(3)
        await api.finishDelete(2, with: .success(()))
        await remove.value
        await api.finishList(0, with: .success(.init(pins: [old])))
        await load.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [new.id])
        XCTAssertTrue(controller.pendingByScope[mainScope, default: []].isEmpty)
    }

    func testCreateResponseCannotUndoConcurrentEditOrRemoval() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let edited = try pin("edited", second: 1)
        let first = Task { await controller.pin(edited.message) }
        await api.waitForRequests(1)
        controller.applyRealtimeEvent(
            .messageUpdated(edited.message.replacingMessageText("changed")))
        await api.finishCreate(0, with: .success(edited))
        await first.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.first?.message.message, "changed")
        controller.applyRealtimeEvent(addedEvent(edited))
        XCTAssertEqual(controller.pinsByScope[mainScope]?.first?.message.message, "changed")

        let removed = try pin("removed", second: 2)
        let second = Task { await controller.pin(removed.message) }
        await api.waitForRequests(2)
        controller.applyRealtimeEvent(
            .pinRemoved(.init(chatId: "chat", pinId: removed.id, messageId: removed.message.id)))
        await api.finishCreate(1, with: .success(removed))
        await second.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [edited.id])
    }

    func testResetFencesLateListsMutationsAndAuthenticationFailure() async throws {
        let api = HeldPinAPI()
        var invalidations = 0
        let controller = ChatPinController(apiClient: api) { invalidations += 1 }
        let old = try pin("old", second: 1)
        let staleLoad = Task { await controller.load(chatID: "chat") }
        await api.waitForRequests(1)
        let staleMutation = Task { await controller.pin(old.message) }
        await api.waitForRequests(2)
        controller.reset()
        let current = Task { await controller.pin(old.message) }
        await api.waitForRequests(3)
        await api.finishList(0, with: .success(.init(pins: [old])))
        await api.finishCreate(1, with: .failure(APIError.invalidToken))
        await staleLoad.value
        await staleMutation.value
        XCTAssertNil(controller.pinsByScope[mainScope])
        XCTAssertEqual(controller.pendingByScope[mainScope], [old.message.id])
        XCTAssertEqual(invalidations, 0)
        XCTAssertNil(controller.errorsByScope[mainScope])
        await api.finishCreate(2, with: .success(old))
        await current.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [old.id])
    }

    func testPartialRealtimeListLoadsAndReconnectReplacesMissedEvents() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let partial = try pin("partial", second: 1)
        let missing = try pin("missing", second: 2)
        controller.applyRealtimeEvent(addedEvent(partial))
        let load = Task { await controller.load(chatID: "chat") }
        await api.waitForRequests(1)
        await api.finishList(0, with: .success(.init(pins: [partial, missing, missing])))
        await load.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [missing.id, partial.id])
        let reconnect = Task { await controller.reconcileAfterReconnect(activeChatIDs: []) }
        await api.waitForRequests(2)
        await api.finishList(1, with: .success(.init(pins: [missing])))
        await reconnect.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [missing.id])
    }

    func testInvalidScopeFailsVisiblyAndRetryInstallsOnlyLivePins() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let wrong = PinResponse(
            id: "wrong", chatId: "another",
            message: try TimelineTestFixtures.message(id: 9, at: 1), pinnedBy: 1,
            pinnedAt: Date())
        let load = Task { await controller.load(chatID: "chat") }
        await api.waitForRequests(1)
        await api.finishList(0, with: .success(.init(pins: [wrong])))
        await load.value
        XCTAssertTrue(controller.failedScopes.contains(mainScope))
        XCTAssertNotNil(controller.errorsByScope[mainScope])
        XCTAssertNil(controller.pinsByScope[mainScope])

        let expired = try pin("expired", second: 3, expiresAt: .distantPast)
        let live = try pin("live", second: 1)
        let retry = Task { await controller.load(chatID: "chat") }
        await api.waitForRequests(2)
        await api.finishList(1, with: .success(.init(pins: [expired, live])))
        await retry.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [live.id])
        XCTAssertTrue(controller.failedScopes.isEmpty)
        XCTAssertNil(controller.errorsByScope[mainScope])
    }

    func testThreadSnapshotsReplayLiveChangesWithoutChangingOtherPinScopes() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let firstScope = ConversationKey(chatID: "chat", threadID: "10")
        let secondScope = ConversationKey(chatID: "chat", threadID: "20")
        let main = try pin("main", second: 1)
        let removed = try threadPin("removed", second: 11, root: "10")
        let edited = try threadPin("edited", second: 12, root: "10")
        let added = try threadPin("added", second: 13, root: "10")
        let other = try threadPin("other", second: 21, root: "20")
        controller.applyRealtimeEvent(addedEvent(main))
        controller.applyRealtimeEvent(addedEvent(other))
        let load = Task { await controller.load(chatID: "chat", threadID: "10") }
        await api.waitForRequests(1)
        controller.applyRealtimeEvent(addedEvent(added))
        controller.applyRealtimeEvent(
            .threadPinRemoved(
                .init(
                    chatId: "chat", pinId: removed.id, messageId: removed.message.id,
                    threadRootId: "10")))
        controller.applyRealtimeEvent(
            .messageUpdated(edited.message.replacingMessageText("edited")))
        await api.finishList(0, with: .success(.init(pins: [removed, edited])))
        await load.value
        XCTAssertEqual(controller.pinsByScope[firstScope]?.map(\.id), [added.id, edited.id])
        XCTAssertEqual(controller.pinsByScope[firstScope]?.last?.message.message, "edited")
        XCTAssertEqual(controller.pinsByScope[secondScope]?.map(\.id), [other.id])
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [main.id])

        // A malformed chat event must not cross into a thread collection.
        controller.applyRealtimeEvent(
            .pinAdded(
                .init(
                    chatId: "chat", pinId: removed.id, messageId: removed.message.id,
                    threadRootId: "10", pin: removed)))
        controller.applyRealtimeEvent(addedEvent(removed))
        XCTAssertEqual(controller.pinsByScope[firstScope]?.map(\.id), [added.id, edited.id])
        let requestedScopes = await api.requestedScopes()
        XCTAssertEqual(requestedScopes, [firstScope])
    }

    func testRootPinMutationsAndFailuresAreIndependentBetweenMainChatAndThread() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let main = try pin("root", second: 10)
        let threadScope = ConversationKey(chatID: "chat", threadID: "10")
        let thread = PinResponse(
            id: "thread-pin", chatId: "chat", threadRootId: "10", message: main.message,
            pinnedBy: 1, pinnedAt: Date())
        let mainCreate = Task { await controller.pin(main.message) }
        await api.waitForRequests(1)
        let threadCreate = Task { await controller.pin(thread.message, threadID: "10") }
        await api.waitForRequests(2)
        XCTAssertEqual(controller.pendingByScope[mainScope], [main.message.id])
        XCTAssertEqual(controller.pendingByScope[threadScope], [main.message.id])
        await api.finishCreate(0, with: .success(main))
        await api.finishCreate(1, with: .failure(APIError.unavailable))
        await mainCreate.value
        await threadCreate.value
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [main.id])
        XCTAssertNil(controller.pinsByScope[threadScope])
        XCTAssertNotNil(controller.errorsByScope[threadScope])
        XCTAssertNil(controller.errorsByScope[mainScope])
        XCTAssertTrue(controller.pendingByScope[threadScope, default: []].isEmpty)

        let retry = Task { await controller.pin(thread.message, threadID: "10") }
        await api.waitForRequests(3)
        await api.finishCreate(2, with: .success(thread))
        await retry.value
        let failedDelete = Task { await controller.unpin(thread) }
        await api.waitForRequests(4)
        await api.finishDelete(3, with: .failure(APIError.unavailable))
        await failedDelete.value
        XCTAssertEqual(controller.pinsByScope[threadScope]?.map(\.id), [thread.id])
        XCTAssertNotNil(controller.errorsByScope[threadScope])
        let delete = Task { await controller.unpin(thread) }
        await api.waitForRequests(5)
        await api.finishDelete(4, with: .success(()))
        await delete.value
        XCTAssertEqual(controller.pinsByScope[threadScope]?.count, 0)
        XCTAssertEqual(controller.pinsByScope[mainScope]?.map(\.id), [main.id])
        XCTAssertNil(controller.errorsByScope[threadScope])
        let requestedScopes = await api.requestedScopes()
        XCTAssertEqual(
            requestedScopes,
            [mainScope, threadScope, threadScope, threadScope, threadScope])
    }

    func testThreadListRejectsAnotherThreadsPinsAndReconnectRefreshesEachScope() async throws {
        let api = HeldPinAPI()
        let controller = ChatPinController(apiClient: api, onInvalidToken: {})
        let firstScope = ConversationKey(chatID: "chat", threadID: "10")
        let wrong = try threadPin("wrong", second: 21, root: "20")
        let load = Task { await controller.load(chatID: "chat", threadID: "10") }
        await api.waitForRequests(1)
        await api.finishList(0, with: .success(.init(pins: [wrong])))
        await load.value
        XCTAssertTrue(controller.failedScopes.contains(firstScope))
        XCTAssertNil(controller.pinsByScope[firstScope])
        XCTAssertNil(controller.errorsByScope[mainScope])
        controller.applyRealtimeEvent(addedEvent(wrong))
        let reconnect = Task { await controller.reconcileAfterReconnect(activeChatIDs: ["chat"]) }
        await api.waitForRequests(4)
        for index in 1...3 { await api.finishList(index, with: .success(.init(pins: []))) }
        await reconnect.value
        let scopes = await api.requestedScopes()
        XCTAssertEqual(
            Set(scopes.suffix(3)),
            [mainScope, firstScope, ConversationKey(chatID: "chat", threadID: "20")])
        XCTAssertTrue(controller.failedScopes.isEmpty)
    }

    private func threadPin(_ id: String, second: Int, root: String) throws -> PinResponse {
        PinResponse(
            id: "pin-\(id)", chatId: "chat", threadRootId: root,
            message: try TimelineTestFixtures.message(
                id: UInt64(second), at: second, fields: ["replyRootId": root]),
            pinnedBy: 1, pinnedAt: Date())
    }

    /// The pinned message's server ID is `second`, so ID order matches `createdAt` order.
    private func pin(_ id: String, second: Int, expiresAt: Date? = nil) throws -> PinResponse {
        PinResponse(
            id: "pin-\(id)", chatId: "chat",
            message: try TimelineTestFixtures.message(id: UInt64(second), at: second), pinnedBy: 1,
            pinnedAt: Date(), expiresAt: expiresAt)
    }

    private func addedEvent(_ pin: PinResponse) -> RealtimeServerEvent {
        let payload = PinUpdatePayload(
            chatId: pin.chatId, pinId: pin.id, messageId: pin.message.id,
            threadRootId: pin.threadRootId, pin: pin)
        return pin.threadRootId == nil ? .pinAdded(payload) : .threadPinAdded(payload)
    }
}

private actor HeldPinAPI: ChahuaAPIClient {
    private var requestCount = 0
    private var scopes: [ConversationKey] = []

    func requestedScopes() -> [ConversationKey] { scopes }
    private var lists: [Int: CheckedContinuation<ListPinsResponse, Error>] = [:]
    private var creates: [Int: CheckedContinuation<PinResponse, Error>] = [:]
    private var deletes: [Int: CheckedContinuation<Void, Error>] = [:]
    private var waiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?

    private enum UnexpectedActivityCall: Error { case unread }
    func unreadMentions(chatID: String, threadID: MessageID?) async throws
        -> UnreadMentionIDsResponse
    {
        throw UnexpectedActivityCall.unread
    }
    func unreadReactions(chatID: String, threadID: MessageID?, after: String?) async throws
        -> UnreadReactionIDsResponse
    {
        throw UnexpectedActivityCall.unread
    }
    func acknowledgeReactions(chatID: String, threadID: MessageID?, readThrough: String?)
        async throws -> UnreadReactionsAckResponse
    {
        throw UnexpectedActivityCall.unread
    }

    func readReceipt(chatID: String, threadID: MessageID?) async throws -> ReadReceiptResponse {
        throw APIError.unavailable
    }
    func readReceiptSettings() async throws -> ReadReceiptSettingsResponse {
        throw APIError.unavailable
    }
    func updateReadReceiptSettings(visibility: ReadReceiptVisibility) async throws
        -> ReadReceiptSettingsResponse
    { throw APIError.unavailable }
    func friendReadReceiptSettings(peerUID: Int32) async throws -> FriendReadReceiptSettingsResponse
    {
        throw APIError.unavailable
    }
    func updateFriendReadReceiptSettings(peerUID: Int32, override: FriendReadReceiptOverride)
        async throws -> FriendReadReceiptSettingsResponse
    { throw APIError.unavailable }

    func waitForRequests(_ count: Int) async {
        guard requestCount < count else { return }
        await withCheckedContinuation { waiter = (count, $0) }
    }

    private func notifyWaiter() {
        guard let waiter, requestCount >= waiter.count else { return }
        self.waiter = nil
        waiter.continuation.resume()
    }

    func finishList(_ index: Int, with result: Result<ListPinsResponse, Error>) {
        lists.removeValue(forKey: index)?.resume(with: result)
    }
    func finishCreate(_ index: Int, with result: Result<PinResponse, Error>) {
        creates.removeValue(forKey: index)?.resume(with: result)
    }
    func finishDelete(_ index: Int, with result: Result<Void, Error>) {
        deletes.removeValue(forKey: index)?.resume(with: result)
    }

    // Ignore cancellation deliberately: reset must fence even a transport that returns late.
    func listPins(chatID: String, threadID: String?) async throws -> ListPinsResponse {
        scopes.append(.init(chatID: chatID, threadID: threadID))
        let index = requestCount
        requestCount += 1
        return try await withCheckedThrowingContinuation {
            lists[index] = $0
            notifyWaiter()
        }
    }

    func createPin(chatID: String, threadID: String?, messageID: MessageID) async throws
        -> PinResponse
    {
        scopes.append(.init(chatID: chatID, threadID: threadID))
        let index = requestCount
        requestCount += 1
        return try await withCheckedThrowingContinuation {
            creates[index] = $0
            notifyWaiter()
        }
    }

    func deletePin(chatID: String, threadID: String?, pinID: String) async throws {
        scopes.append(.init(chatID: chatID, threadID: threadID))
        let index = requestCount
        requestCount += 1
        try await withCheckedThrowingContinuation {
            deletes[index] = $0
            notifyWaiter()
        }
    }

    func authenticate(candidateJWT: String) async throws -> MeResponse {
        throw APIError.unavailable
    }
    func createDevSession(uid: Int32, clientID: String) async throws -> String {
        throw APIError.unavailable
    }
    func me() async throws -> MeResponse { throw APIError.unavailable }
    func attachmentConfig() async throws -> AttachmentConfigResponse { throw APIError.unavailable }
    func requestAttachmentUpload(
        fileName: String, contentType: String, purpose: AttachmentUploadPurpose,
        size: Int64, width: Int, height: Int
    ) async throws -> OutgoingUploadAllocation { throw APIError.unavailable }
    func listOwnedStickerPacks() async throws -> [StickerPackSummary] { throw APIError.unavailable }
    func listSubscribedStickerPacks() async throws -> [StickerPackSummary] {
        throw APIError.unavailable
    }
    func listFavoriteStickers() async throws -> [MessageStickerResponse] {
        throw APIError.unavailable
    }
    func getSticker(id: String) async throws -> StickerDetailResponse { throw APIError.unavailable }
    func getStickerPack(id: String) async throws -> StickerPackDetailResponse {
        throw APIError.unavailable
    }
    func setStickerFavorite(id: String, favorite: Bool) async throws { throw APIError.unavailable }
    func setStickerPackSubscription(id: String, subscribed: Bool) async throws {
        throw APIError.unavailable
    }
    func createStickerPack(name: String, description: String?) async throws -> StickerPackSummary {
        throw APIError.unavailable
    }
    func updateStickerPack(
        id: String, name: String?, description: String?, visibility: StickerPackVisibility?
    ) async throws
        -> StickerPackSummary
    { throw APIError.unavailable }
    func deleteStickerPack(id: String) async throws { throw APIError.unavailable }
    func uploadStickerToPack(
        id: String, upload: StickerUpload, emoji: String?, name: String?
    ) async throws -> MessageStickerResponse { throw APIError.unavailable }
    func createStickerFromMessage(
        packID: String, chatID: String, messageID: MessageID, emoji: String?, name: String?
    ) async throws -> MessageStickerResponse { throw APIError.unavailable }
    func removeStickerFromPack(id: String, stickerID: String) async throws {
        throw APIError.unavailable
    }
    func updateStickerPackOrder(_ order: [StickerPackOrderUpdate]) async throws {
        throw APIError.unavailable
    }
    func conversationDifference(cursor: String?) async throws -> ConversationDifference {
        throw APIError.unavailable
    }
    func getEntries(conversations: [ConversationRef]) async throws -> ConversationEntries {
        throw APIError.unavailable
    }
    func getUnreadSnapshot(limit: Int?, after: ConversationRef?) async throws
        -> UnreadSnapshotResponse
    {
        throw APIError.unavailable
    }
    func getUnreadStates(conversations: [ConversationRef]) async throws -> UnreadStatesResponse {
        throw APIError.unavailable
    }
    func advanceRead(conversation: ConversationRef, messageID: MessageID) async throws
        -> AdvanceReadResponse
    {
        throw APIError.unavailable
    }
    func listChats(query: ListChatsQuery) async throws -> ListChatsResponse {
        throw APIError.unavailable
    }
    func archiveChat(chatID: String) async throws { throw APIError.unavailable }
    func unarchiveChat(chatID: String) async throws { throw APIError.unavailable }
    func archiveThread(chatID: String, threadID: String) async throws { throw APIError.unavailable }
    func unarchiveThread(chatID: String, threadID: String) async throws {
        throw APIError.unavailable
    }
    func listThreads(query: ListThreadsQuery) async throws -> ListThreadsResponse {
        throw APIError.unavailable
    }
    func sendThreadMessage(chatID: String, threadID: String, body: CreateMessageBody) async throws
        -> MessageResponse
    { throw APIError.unavailable }
    func markChatRead(chatID: String, messageID: MessageID) async throws -> ReadStateResponse {
        throw APIError.unavailable
    }
    func markChatUnread(chatID: String) async throws -> ReadStateResponse {
        throw APIError.unavailable
    }
    func markThreadRead(chatID: String, threadID: String, messageID: MessageID) async throws
        -> ReadStateResponse
    { throw APIError.unavailable }
    func listMessages(chatID: String, query: ListMessagesQuery) async throws -> ListMessagesResponse
    { throw APIError.unavailable }
    func sendMessage(chatID: String, body: CreateMessageBody) async throws -> MessageResponse {
        throw APIError.unavailable
    }
    func getMessage(chatID: String, messageID: MessageID) async throws -> MessageResponse {
        throw APIError.unavailable
    }

    func getReactionDetails(chatID: String, messageID: MessageID) async throws
        -> ReactionDetailResponse
    {
        throw APIError.unavailable
    }
    func deleteMessage(chatID: String, messageID: MessageID) async throws {
        throw APIError.unavailable
    }
    func putReaction(chatID: String, messageID: MessageID, emoji: String) async throws {
        throw APIError.unavailable
    }
    func deleteReaction(chatID: String, messageID: MessageID, emoji: String) async throws {
        throw APIError.unavailable
    }
    func groupInfo(chatID: String) async throws -> GroupInfoResponse { throw APIError.unavailable }
    func listMembers(chatID: String, query: ListMembersQuery) async throws -> ListMembersResponse {
        throw APIError.unavailable
    }
    func updateGroupMemberRole(chatID: String, uid: Int32, role: GroupRole) async throws
        -> MemberResponse
    { throw APIError.unavailable }
    func removeGroupMember(chatID: String, uid: Int32, deleteMessages: MemberMessageRecall?)
        async throws
    { throw APIError.unavailable }
    func friendRelationship(peerUID: Int32) async throws -> FriendRelationshipResponse {
        throw APIError.unavailable
    }
}
