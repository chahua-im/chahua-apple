import ChahuaAPI
import Combine
import Foundation
import SwiftUI
import XCTest

@testable import chahua_apple

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

@MainActor
final class ChatStoreTests: XCTestCase {
    func testCaptionOnlyEditEncodesRetainedAttachmentsAndAppliesServerResponse() async throws {
        let image = AttachmentResponse(
            id: "image", url: "https://example.com/image", kind: "image/png", size: 42,
            fileName: "image.png")
        let file = AttachmentResponse(
            id: "file", url: "https://example.com/file", kind: "application/pdf", size: 24,
            fileName: "file.pdf")
        let message = try TimelineTestFixtures.message(id: 1, at: 0, text: "caption")
            .replacingAttachments([image, file])
        // Refreshed media metadata distinguishes the server response from the optimistic edit.
        let refreshedImage = AttachmentResponse(
            id: image.id, url: "https://example.com/refreshed-image", kind: image.kind,
            size: image.size, fileName: image.fileName)
        let response = message.replacingMessageText("edited caption")
            .replacingAttachments([refreshedImage, file])
        let api = FakeChatAPI(messageResults: [
            "chat": [.success(try TimelineTestFixtures.page([message]))]
        ])
        await api.setMessageUpdateResults([.success(response)])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.retainChatForNavigation(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .dm))
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: false, source: store,
            messageStore: store.conversationMessages)
        defer { model.close() }
        await model.open()

        let succeeded = await store.updateMessage(message, text: " edited caption ")
        XCTAssertTrue(succeeded)
        let bodies = await api.messageUpdateBodies
        let body = try XCTUnwrap(bodies.first)
        let encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any])
        XCTAssertEqual(encoded["attachmentIds"] as? [String], ["image", "file"])
        XCTAssertEqual(encoded["message"] as? String, "edited caption")
        let updated = try XCTUnwrap(
            model.rows.compactMap { row -> MessageResponse? in
                guard case .message(let row) = row else { return nil }
                return row.entry.remoteMessage
            }.first)
        XCTAssertEqual(updated, response)
        XCTAssertEqual(updated.attachments.map(\.id), ["image", "file"])
        XCTAssertEqual(updated.message, "edited caption")
        XCTAssertTrue(updated.isEdited)
        XCTAssertTrue(updated.hasAttachments)
    }

    func testEditingAttachmentSelectionPreservesOrderAndExplicitRemoval() async throws {
        let first = AttachmentResponse(
            id: "first", url: "https://example.com/first", kind: "image/png", size: 42,
            fileName: "first.png")
        let second = AttachmentResponse(
            id: "second", url: "https://example.com/second", kind: "application/pdf", size: 24,
            fileName: "second.pdf")
        var message = try TimelineTestFixtures.message(id: 1, at: 0, text: "caption")
            .replacingAttachments([first, second])
        let selections = [[second, first], [second], []]
        let responses = selections.map {
            message.replacingMessageText("caption").replacingAttachments($0)
        }
        let api = FakeChatAPI(messageResults: [
            "chat": [.success(try TimelineTestFixtures.page([message]))]
        ])
        await api.setMessageUpdateResults(responses.map { .success($0) })
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.retainChatForNavigation(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .dm))
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: false, source: store,
            messageStore: store.conversationMessages)
        defer { model.close() }
        await model.open()
        var observed: [[AttachmentResponse]] = []
        let observer = store.conversationMessages.changes.sink { change in
            if case .realtime(.messageUpdated(let updated)) = change {
                observed.append(updated.attachments)
            }
        }
        defer { observer.cancel() }
        for response in responses {
            let succeeded = await store.updateMessage(
                message, text: "caption", attachmentIDs: response.attachments.map(\.id))
            XCTAssertTrue(succeeded)
            let updated = model.rows.compactMap { row -> MessageResponse? in
                guard case .message(let row) = row else { return nil }
                return row.entry.remoteMessage
            }.first
            XCTAssertEqual(updated, response)
            message = response
        }
        let bodies = await api.messageUpdateBodies
        XCTAssertEqual(bodies.map(\.attachmentIds), [["second", "first"], ["second"], []])
        XCTAssertEqual(observed, selections.flatMap { [$0, $0] })
    }

    func testEditingRejectsMissingAttachmentRecordsInsteadOfUnlinkingMedia() async throws {
        let message = try TimelineTestFixtures.message(
            id: 1, at: 0, text: "caption", fields: ["hasAttachments": true])
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let defaultSelection = await store.updateMessage(message, text: "edited")
        let emptySelection = await store.updateMessage(
            message, text: "edited", attachmentIDs: [])
        XCTAssertFalse(defaultSelection)
        XCTAssertFalse(emptySelection)
        let bodies = await api.messageUpdateBodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func testEditingRetainsAndUnlinksUnavailableAttachmentsWithoutUploading() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.retainChatForNavigation(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .dm))
        let unavailable = AttachmentResponse(
            id: "gone", url: "https://example.com/gone", kind: "image/png", size: 42,
            fileName: "gone.png", state: .unavailable)
        let available = AttachmentResponse(
            id: "live", url: "https://example.com/live", kind: "image/png", size: 24,
            fileName: "live.png")
        let message = try TimelineTestFixtures.message(id: 1, at: 0, text: "caption")
            .replacingAttachments([unavailable, available])
        var observed: [[AttachmentResponse]] = []
        let observer = store.conversationMessages.changes.sink { change in
            if case .realtime(.messageUpdated(let updated)) = change {
                observed.append(updated.attachments)
            }
        }
        defer { observer.cancel() }
        // The existing fake rejects updates after capturing their bodies, exercising rollback too.
        let retained = await store.updateMessage(
            message, text: "", attachmentIDs: ["gone", "live"])
        XCTAssertFalse(retained)
        let unlinked = await store.updateMessage(message, text: "caption", attachmentIDs: ["live"])
        XCTAssertFalse(unlinked)
        let bodies = await api.messageUpdateBodies
        XCTAssertEqual(bodies.map(\.attachmentIds), [["gone", "live"], ["live"]])
        XCTAssertEqual(bodies.map(\.message), ["", "caption"])
        XCTAssertEqual(
            observed,
            [
                [unavailable, available], [unavailable, available], [available],
                [unavailable, available],
            ])
        XCTAssertTrue(store.outgoingQueue.snapshots.isEmpty)
    }

    func testCreateGroupUsesCurrentAccountPermissions() throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        XCTAssertFalse(store.canCreateGroup)
        for permission in ["chat.create", "permission.all", "chat.read"] {
            store.currentUserProfile = try JSONDecoder().decode(
                MeResponse.self,
                from: Data(
                    #"{"uid":1,"username":"Ada","gender":0,"stickerPackOrder":[],"permissions":["\#(permission)"]}"#
                        .utf8))
            XCTAssertEqual(store.canCreateGroup, permission != "chat.read")
        }
    }

    func testPrivacyExceptionsRoundTripRetryAndInheritForBothPolicies() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":0,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let user = MemberSummary(uid: 17, username: "Friend", gender: 0)
        func settle(_ model: PrivacyExceptionsModel) async throws {
            for _ in 0..<100 {
                if !model.isSaving { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Privacy write did not settle")
        }
        for kind in PrivacyExceptionKind.allCases {
            let model = PrivacyExceptionsModel(store: store, kind: kind)
            await model.load()
            XCTAssertEqual(model.rows, [])
            await api.setPrivacyWriteFailure(true)
            model.save(user: user, share: true)
            model.save(user: user, share: false)
            try await settle(model)
            XCTAssertTrue(model.saveFailed)
            XCTAssertEqual(model.rows, [])
            await api.setPrivacyWriteFailure(false)
            model.retrySave()
            try await settle(model)
            XCTAssertEqual(model.rows, [.init(user: user, share: true)])
            model.save(user: user, share: false)
            try await settle(model)
            XCTAssertEqual(model.rows, [.init(user: user, share: false)])
            model.save(user: user, share: nil)
            try await settle(model)
            XCTAssertEqual(model.rows, [])
            switch kind {
            case .presence:
                let settings = try await store.friendPresenceSettings(peerUID: user.uid)
                XCTAssertEqual(settings.override, .inherit)
            case .readReceipts:
                let settings = try await store.friendReadReceiptSettings(peerUID: user.uid)
                XCTAssertEqual(settings.override, .inherit)
            }
            model.save(user: user, share: true)
            try await settle(model)
            model.clear()
            try await settle(model)
            XCTAssertEqual(model.rows, [])
            await model.load()
            XCTAssertEqual(model.rows, [])
        }
        let writes = await api.privacyWriteCount
        XCTAssertEqual(
            writes, 12, "Duplicate taps are ignored; retry retains the original share choice")
    }

    func testPrivacyExceptionsDiscardLateAccountWriteAndResetFailure() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":0,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let model = PrivacyExceptionsModel(store: store, kind: .presence)
        await model.load()
        await api.holdPrivacyWrite()
        model.save(user: .init(uid: 17, gender: 0), share: false)
        await api.waitForPrivacyWrite()
        store.reset()
        XCTAssertNil(model.rows)
        XCTAssertFalse(model.isSaving)
        await api.releasePrivacyWrite()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(model.rows, "Old account completion cannot repopulate a reset editor")
        XCTAssertFalse(model.saveFailed)
    }

    private func difference(
        _ cursor: String, complete: Bool = false, reset: String? = nil,
        chats: [ChatEntry] = [], threads: [ThreadEntry] = [], unreadStates: [ListReadState] = [],
        muted: Bool = false, showMembershipMessages: Bool = true,
        sharedRevision: Int64 = 1, personalRevision: Int64 = 1
    ) -> ConversationDifference {
        .init(
            cursor: cursor, complete: complete, reset: reset,
            chatSettings: .init(showMembershipMessages: showMembershipMessages),
            notificationSettings: .init(
                muteGroupChatsByDefault: muted, muteDirectChatsByDefault: muted),
            sharedRevision: sharedRevision, personalRevision: personalRevision,
            chats: chats, threads: threads, unreadStates: unreadStates)
    }

    private func durableListState(_ db: ChahuaLocalStore) async throws -> ListSyncState {
        let epoch = try await db.cacheEpoch()
        return try await db.listSyncState(epoch: epoch)
    }

    private func assertNoLegacyLists(_ api: FakeChatAPI) async {
        let chats = await api.recordedChatQueries()
        let threads = await api.recordedThreadQueries()
        XCTAssertTrue(chats.isEmpty)
        XCTAssertTrue(threads.isEmpty)
    }

    func testNativeBaselineFollowsReturnedTokensAndKeepsOldInstallVisible() async throws {
        let api = FakeChatAPI()
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        let epoch = try await db.cacheEpoch()
        try await db.cacheList(
            .activeChats, items: [.chat(chat(id: "1"))],
            seen: [.init(chatID: "1")], epoch: epoch)
        store.setNetworkAuthorized(false)
        await store.loadActiveChats()
        XCTAssertEqual(store.state.chats.map(\.id), ["1"])
        await api.holdNextDifferenceRequest()
        await api.setDifferenceResults([
            .success(difference("middle", chats: [nativeChatFixture(chat(id: "2"))])),
            .success(difference("catchup")),
            .success(difference("done", complete: true)),
        ])
        store.setNetworkAuthorized(true)
        let pass = Task {
            await store.retryConversations(chats: true, threads: true, archived: false)
        }
        await api.waitForDifferenceRequest()
        XCTAssertEqual(store.state.chats.map(\.id), ["1"])
        await api.resumeDifferenceRequest(
            with: .success(difference("B", reset: "noBaseline")))
        await pass.value
        let cursors = await api.recordedDifferenceCursors()
        XCTAssertEqual(cursors, [nil, "B", "middle", "catchup"])
        XCTAssertEqual(store.state.chats.map(\.id), ["2"])
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "done")
        XCTAssertNil(saved.stagingToken)
        await assertNoLegacyLists(api)
    }

    func testNativeRetryResumesStageAndManualRefreshUsesInstalledCursorUntilReset() async throws {
        let api = FakeChatAPI()
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(difference("C", chats: [nativeChatFixture(chat(id: "2"))])),
            .failure(APIError.unavailable),
        ])
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        let failed = try await durableListState(db)
        XCTAssertEqual(failed.stagingToken, "C")
        XCTAssertNil(failed.installedToken)
        XCTAssertTrue(store.state.chats.isEmpty)
        await api.setDifferenceResults([.success(difference("D", complete: true))])
        await store.retryConversations(chats: true, threads: true, archived: false)
        XCTAssertEqual(store.state.chats.map(\.id), ["2"])
        await api.setDifferenceResults([.success(difference("E", complete: true))])
        await store.refreshConversations(chats: true, threads: true, archived: false)
        XCTAssertEqual(store.state.chats.map(\.id), ["2"])
        await api.setDifferenceResults([
            .success(difference("fresh", reset: "expired")),
            .success(difference("final", complete: true)),
        ])
        await store.refreshConversations(chats: true, threads: true, archived: false)
        let cursors = await api.recordedDifferenceCursors()
        XCTAssertEqual(cursors, [nil, "B", "C", "C", "D", "E", "fresh"])
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "final")
        XCTAssertTrue(store.state.chats.isEmpty)
        await assertNoLegacyLists(api)
    }

    func testNativeRepeatedResetPersistsFreshTokenThenStops() async throws {
        let api = FakeChatAPI()
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(difference("C", reset: "unknownFutureReason")),
        ])
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.stagingToken, "C")
        XCTAssertNil(saved.installedToken)
        XCTAssertEqual(store.state.chatListLoadPhase, .failed)
        let cursors = await api.recordedDifferenceCursors()
        XCTAssertEqual(cursors, [nil, "B"])
        await api.setDifferenceResults([.success(difference("done", complete: true))])
        await store.retryConversations(chats: true, threads: true, archived: false)
        let resumed = await api.recordedDifferenceCursors()
        XCTAssertEqual(resumed, [nil, "B", "C"])
        await assertNoLegacyLists(api)
    }

    func testNativeIncompleteRepeatedTokenFailsWithoutLegacyOrTokenAdvance() async throws {
        let api = FakeChatAPI()
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(difference("B", chats: [nativeChatFixture(chat(id: "3"))])),
        ])
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.stagingToken, "B")
        XCTAssertNil(saved.installedToken)
        XCTAssertTrue(store.state.chats.isEmpty)
        XCTAssertEqual(store.state.chatListLoadPhase, .failed)
        await assertNoLegacyLists(api)
    }

    func testNativeCompleteEmptyPageUpdatesSettingsAndRetainsLowerSavedPage() async throws {
        let api = FakeChatAPI()
        let rows = (1...51).map { nativeChatFixture(chat(id: "\($0)")) }
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(difference("installed", complete: true, chats: rows)),
        ])
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        XCTAssertEqual(store.state.chats.count, 50)
        XCTAssertTrue(store.state.savedListHasMore.contains(.activeChats))
        await api.setDifferenceResults([
            .success(difference("settings", complete: true, muted: true))
        ])
        await store.retryConversations(chats: true, threads: true, archived: false)
        XCTAssertEqual(store.state.notificationDefaults?.muteGroupChatsByDefault, true)
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "settings")
        XCTAssertEqual(saved.installedNotificationSettings?.muteDirectChatsByDefault, true)
        await store.loadMoreSavedConversations(chats: true, threads: false, archived: false)
        XCTAssertEqual(store.state.chats.count, 51)
        XCTAssertEqual(Set(store.state.chats.map(\.id)), Set(rows.map(\.id)))
        await assertNoLegacyLists(api)
    }

    func testNativePatchRecoveryDoesNotAdvanceOnFailureAndUsesFreshEntryOnRetry() async throws {
        let api = FakeChatAPI()
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        let latest = try TimelineTestFixtures.message(id: 12, chatID: "1", senderID: 2, at: 12)
        let dm = ChatListItem(
            id: "1", name: "Ada", unreadCount: 4,
            peerLastReadMessageId: MessageID(9), archived: false, kind: .dm)
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference(
                    "installed", complete: true, chats: [nativeChatFixture(dm, latest: latest)])),
        ])
        await store.retryConversations(chats: true, threads: true, archived: false)
        let existing = ConversationRef(chatId: "1")
        let unknown = ConversationRef(chatId: "2")
        let page = difference(
            "patched", complete: true,
            unreadStates: [
                .init(
                    state: .init(
                        conversation: existing, category: .dm, archived: false, muted: false,
                        lastReadMessageId: latest.id, unreadMessageCount: 0)),
                .init(
                    state: .init(
                        conversation: unknown, category: .group, archived: false, muted: false,
                        unreadMessageCount: 8)),
            ], sharedRevision: 2, personalRevision: 3)
        await api.setDifferenceResults([.success(page)])
        await api.setEntryResults([.failure(APIError.http(status: 500, body: Data()))])
        await store.retryConversations(chats: true, threads: true, archived: false)
        let unchanged = try await durableListState(db)
        XCTAssertEqual(unchanged.installedToken, "installed")
        XCTAssertEqual(store.state.chats.first?.unreadCount, 4)
        XCTAssertEqual(store.listReadReceipts.values[.init(chatID: "1")], MessageID(9))

        let recovered = ChatListItem(
            id: "2", name: "Recovered", unreadCount: 3, archived: false, kind: .group)
        await api.setDifferenceResults([.success(page)])
        await api.setEntryResults([
            .success(
                .init(
                    sharedRevision: 2, personalRevision: 4, chats: [nativeChatFixture(recovered)]))
        ])
        await store.retryConversations(chats: true, threads: true, archived: false)
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "patched")
        XCTAssertEqual(saved.installedPersonalRevision, 3)
        XCTAssertEqual(store.chat(id: "1")?.name, "Ada")
        XCTAssertEqual(store.chat(id: "1")?.lastMessage, latest.replyPreview)
        XCTAssertEqual(store.chat(id: "1")?.unreadCount, 0)
        XCTAssertNil(store.listReadReceipts.values[.init(chatID: "1")])
        XCTAssertEqual(store.chat(id: "2")?.unreadCount, 3)
        let requests = await api.entrySelections
        XCTAssertEqual(requests, [[unknown], [unknown]])
        await assertNoLegacyLists(api)
    }

    func testSyncReplyDeletionRepairsOnlyItsThreadThenBatchesCleanup() async throws {
        let api = FakeChatAPI()
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        let rows = try (1...39).map { id in
            nativeThreadFixture(try ScopeTestFixtures.thread(chatID: "1", id: UInt64(id)))
        }
        let parent = nativeChatFixture(chat(id: "1"))
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(difference("installed", complete: true, chats: [parent], threads: rows)),
        ])
        await store.refreshConversationListsAfterReconnect()
        XCTAssertEqual(store.state.threads.count, 39)
        try await cache.resetSyncChat(chatID: "1", cursor: "base", purge: false)
        store.beginMessageSyncAttempt(1, socket: RealtimeTestSocket())
        try await store.startMessageSync()
        let first = ConversationRef(chatId: "1", threadId: MessageID(1))
        let remaining = (2...39).map {
            ConversationRef(chatId: "1", threadId: MessageID(UInt64($0)))
        }
        await api.setEntryResults([
            .success(.init(sharedRevision: 2, personalRevision: 1, removed: [first])),
            .success(
                .init(sharedRevision: 3, personalRevision: 1, chats: [parent], removed: remaining)),
        ])
        let repaired = expectation(description: "Deleted last reply removes only its thread")
        let cleaned = expectation(description: "Completed cleanup removes remaining threads")
        let observation = store.$state.map(\.threads.count).removeDuplicates().sink { count in
            if count == 38 { repaired.fulfill() }
            if count == 0 { cleaned.fulfill() }
        }
        defer { observation.cancel() }
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "base", to: "deleted",
                    changes: [.delete(messageID: MessageID(500), threadRootID: MessageID(1))])),
            currentUserID: 1)
        await fulfillment(of: [repaired], timeout: 3)
        let firstRequests = await api.entrySelections
        XCTAssertEqual(firstRequests, [[first]])
        await store.applyRealtimeEvent(
            .messagesBulkDeleted(.init(chatId: "1", messageIds: [MessageID(2)], complete: false)),
            currentUserID: 1)
        let recalled = store.state.threads.first { $0.threadRootMessage.id == MessageID(2) }
        XCTAssertEqual(recalled?.threadRootMessage.isDeleted, true)
        await store.applyRealtimeEvent(
            .messagesBulkDeleted(
                .init(
                    chatId: "1", messageIds: [], complete: true,
                    threadRootIds: remaining.compactMap(\.threadId))), currentUserID: 1)
        await fulfillment(of: [cleaned], timeout: 3)
        let requests = await api.entrySelections
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests.last ?? []), Set(remaining + [.init(chatId: "1")]))
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "installed")
    }

    func testNativeRowRepairsDeduplicateAndContinueAfterFailedBatch() async throws {
        let api = FakeChatAPI()
        let (store, _, _, _) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(difference("installed", complete: true)),
        ])
        await store.refreshConversationListsAfterReconnect()
        await api.setEntryResults([.failure(APIError.unavailable)])
        for id in Array(1...101) + [1, 2] {
            await store.applyRealtimeEvent(
                .threadMembershipChanged(.init(threadRootId: String(id), chatId: "1")),
                currentUserID: 1)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await api.entrySelections.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let requests = await api.entrySelections
        XCTAssertEqual(requests.map(\.count), [100, 1])
        XCTAssertEqual(
            Set(requests.flatMap { $0 }),
            Set(
                (1...101).map {
                    ConversationRef(chatId: "1", threadId: MessageID(UInt64($0)))
                }))
    }

    func testNativeHeldPageCannotPublishAfterAccountReset() async throws {
        let api = FakeChatAPI()
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        await api.holdNextDifferenceRequest()
        let pass = Task {
            await store.retryConversations(chats: true, threads: true, archived: false)
        }
        await api.waitForDifferenceRequest()
        store.reset()
        cache.setSession(uid: nil)
        await api.resumeDifferenceRequest(
            with: .success(difference("B", reset: "noBaseline")))
        await pass.value
        await cache.fenceForSignOut()
        XCTAssertTrue(store.state.chats.isEmpty)
        let saved = try await durableListState(db)
        XCTAssertNil(saved.installedToken)
        XCTAssertNil(saved.stagingToken)
        await assertNoLegacyLists(api)
    }
    func testNativeSimultaneousViewsJoinAndDirtySignalsCoalesceOneFollowup() async throws {
        let api = FakeChatAPI()
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(difference("installed", complete: true)),
        ])
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        await api.holdNextDifferenceRequest()
        await api.setDifferenceResults([.success(difference("followup", complete: true))])
        let reconnect = Task { await store.refreshConversationListsAfterReconnect() }
        await api.waitForDifferenceRequest()
        let joined = expectation(description: "Views and invalidations enter the shared pass")
        joined.expectedFulfillmentCount = 5
        let manual = Task {
            joined.fulfill()
            await store.refreshConversations(chats: true, threads: true, archived: false)
        }
        let chats = Task {
            joined.fulfill()
            await store.loadActiveChats()
        }
        let threads = Task {
            joined.fulfill()
            await store.loadActiveThreads()
        }
        let dirtyOne = Task {
            joined.fulfill()
            await store.refreshConversationListsAfterReconnect()
        }
        let dirtyTwo = Task {
            joined.fulfill()
            await store.refreshConversationListsAfterReconnect()
        }
        await fulfillment(of: [joined], timeout: 1)
        await api.resumeDifferenceRequest(
            with: .success(difference("delta", complete: true)))
        await reconnect.value
        await manual.value
        await chats.value
        await threads.value
        await dirtyOne.value
        await dirtyTwo.value
        let cursors = await api.recordedDifferenceCursors()
        XCTAssertEqual(cursors, [nil, "B", "installed", "delta"])
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "followup")
        await assertNoLegacyLists(api)
    }

    func testNativeHeldArchiveProjectionRetriesWithoutResurrectingActiveRow() async throws {
        let api = FakeChatAPI()
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference("installed", complete: true, chats: [nativeChatFixture(chat(id: "5"))])),
        ])
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        store.setNetworkAuthorized(false)
        await store.loadArchivedChats()
        store.setNetworkAuthorized(true)
        await api.holdNextDifferenceRequest()
        let archived = ChatListItem(
            id: "5", name: "Archived", unreadCount: 0, archived: true, kind: .group)
        await api.setDifferenceResults([
            .success(difference("fresh", complete: true, chats: [nativeChatFixture(archived)])),
            .success(difference("fresh", complete: true)),
        ])
        let pass = Task {
            await store.retryConversations(chats: true, threads: true, archived: false)
        }
        await api.waitForDifferenceRequest()
        await store.applyRealtimeEvent(
            .chatArchiveStateChanged(.init(chatId: "5", archived: true)), currentUserID: 1)
        await api.resumeDifferenceRequest(
            with: .success(
                difference("stale", complete: true, chats: [nativeChatFixture(chat(id: "5"))])))
        await pass.value
        XCTAssertTrue(store.state.chats.isEmpty)
        XCTAssertEqual(store.state.archivedChats.map(\.id), ["5"])
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "fresh")
        let cursors = await api.recordedDifferenceCursors()
        XCTAssertEqual(Array(cursors.prefix(4)), [nil, "B", "installed", "installed"])
        await assertNoLegacyLists(api)
    }
    func testNativeHeldRevokedRowCannotAdvanceStaleProjection() async throws {
        let api = FakeChatAPI()
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference("installed", complete: true, chats: [nativeChatFixture(chat(id: "6"))])),
        ])
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        await api.holdNextDifferenceRequest()
        await api.setDifferenceResults([
            .success(
                .init(
                    cursor: "revoked", complete: true,
                    chatSettings: .init(showMembershipMessages: true),
                    notificationSettings: .init(
                        muteGroupChatsByDefault: false, muteDirectChatsByDefault: false),
                    sharedRevision: 1, personalRevision: 1, removed: [.init(chatId: "6")])),
            .success(difference("revoked", complete: true)),
        ])
        let pass = Task {
            await store.retryConversations(chats: true, threads: true, archived: false)
        }
        await api.waitForDifferenceRequest()
        cache.revoke("6")
        await api.resumeDifferenceRequest(
            with: .success(
                difference("stale", complete: true, chats: [nativeChatFixture(chat(id: "6"))])))
        await pass.value
        XCTAssertTrue(store.state.chats.isEmpty)
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "revoked")
        let rows = try await cache.read { try await $0.cachedList(.activeChats) }
        XCTAssertTrue(rows?.items.isEmpty == true)
        XCTAssertTrue(cache.accessRevoked("6"))
        await api.setDifferenceResults([
            .success(
                difference("rejoined", complete: true, chats: [nativeChatFixture(chat(id: "6"))]))
        ])
        await store.retryConversations(chats: true, threads: true, archived: false)
        XCTAssertEqual(store.state.chats.map(\.id), ["6"])
        XCTAssertFalse(cache.accessRevoked("6"))
        let rejoined = try await durableListState(db)
        XCTAssertEqual(rejoined.installedToken, "rejoined")
        await assertNoLegacyLists(api)
    }
    func testNativeHeldReadProjectionCannotRestoreUnreadCounts() async throws {
        let api = FakeChatAPI(
            readResults: [.success(.init(lastReadMessageId: MessageID(9), unreadCount: 0))])
        let unread = ChatListItem(
            id: "7", unreadCount: 7, archived: false, kind: .group)
        let read = ChatListItem(
            id: "7", unreadCount: 0, lastReadMessageId: MessageID(9),
            archived: false, kind: .group)
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(difference("installed", complete: true, chats: [nativeChatFixture(unread)])),
        ])
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        await api.holdNextDifferenceRequest()
        await api.setDifferenceResults([
            .success(difference("read", complete: true, chats: [nativeChatFixture(read)])),
            .success(difference("read", complete: true)),
        ])
        let pass = Task {
            await store.retryConversations(chats: true, threads: true, archived: false)
        }
        await api.waitForDifferenceRequest()
        try await store.markRead(chatID: "7", threadID: nil, messageID: MessageID(9))
        await api.resumeDifferenceRequest(
            with: .success(difference("stale", complete: true, chats: [nativeChatFixture(unread)])))
        await pass.value
        XCTAssertEqual(store.state.chats.first?.unreadCount, 0)
        XCTAssertEqual(store.state.chats.first?.lastReadMessageId, MessageID(9))
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "read")
        let rows = try await db.cachedList(.activeChats)
        guard case .chat(let persisted)? = rows?.items.first else {
            return XCTFail("Expected the committed read chat")
        }
        XCTAssertEqual(persisted.unreadCount, 0)
        XCTAssertEqual(persisted.lastReadMessageId, MessageID(9))
        await assertNoLegacyLists(api)
    }

    func testNativeHeldPolicyProjectionCannotRestoreRestrictiveSettings() async throws {
        let api = FakeChatAPI()
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference("installed", complete: true, chats: [nativeChatFixture(chat(id: "8"))])),
        ])
        let (store, _, _, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.retryConversations(chats: true, threads: true, archived: false)
        await api.holdNextDifferenceRequest()
        await api.setDifferenceResults([
            .success(difference("private", complete: true, showMembershipMessages: false)),
            .success(difference("private", complete: true, showMembershipMessages: false)),
        ])
        let pass = Task {
            await store.retryConversations(chats: true, threads: true, archived: false)
        }
        await api.waitForDifferenceRequest()
        await store.applyRealtimeEvent(
            .chatSettingsChanged(.init(showMembershipMessages: false)), currentUserID: 1)
        await api.resumeDifferenceRequest(
            with: .success(difference("stale", complete: true)))
        await pass.value
        let saved = try await durableListState(db)
        XCTAssertEqual(saved.installedToken, "private")
        XCTAssertEqual(saved.installedChatSettings?.showMembershipMessages, false)
        await assertNoLegacyLists(api)
    }

    func testNativeServerAuthenticationAndDecodeFailuresNeverSelectLegacy() async throws {
        let errors: [Error] = [
            APIError.http(status: 500, body: Data()),
            APIError.http(status: 401, body: Data()),
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid list")),
        ]
        for error in errors {
            let api = FakeChatAPI()
            let (store, _, _, db) = try await makeDurableReadStore(api: api)
            await api.setDifferenceResults([
                .success(difference("B", reset: "noBaseline")),
                .success(
                    difference(
                        "installed", complete: true, chats: [nativeChatFixture(chat(id: "9"))])),
            ])
            await store.retryConversations(chats: true, threads: true, archived: false)
            await api.setDifferenceResults([.failure(error)])
            await store.retryConversations(chats: true, threads: true, archived: false)
            XCTAssertEqual(store.state.chats.map(\.id), ["9"])
            let saved = try await durableListState(db)
            XCTAssertEqual(saved.installedToken, "installed")
            XCTAssertNil(saved.stagingToken)
            let cursors = await api.recordedDifferenceCursors()
            XCTAssertEqual(cursors, [nil, "B", "installed"])
            await assertNoLegacyLists(api)
            store.reset()
        }
    }

    func testListPageWriterRejectsRevokedAndSupersededAccountResponses() async throws {
        let (store, _, cache, db) = try await makeDurableReadStore(api: FakeChatAPI())
        defer { store.reset() }
        let page = difference("baseline", reset: "noBaseline")
        let pending = try await cache.startListPage()
        let refused = try await cache.commitListPage(page, token: pending, accepting: { false })
        XCTAssertEqual(refused, .stale)
        let epoch = try await db.cacheEpoch()
        let unchanged = try await db.listSyncState(epoch: epoch)
        XCTAssertNil(unchanged.stagingToken)

        cache.revoke("chat")
        let revoked = try await cache.commitListPage(page, token: pending, accepting: { true })
        XCTAssertEqual(revoked, .stale)
        let fresh = try await cache.startListPage()
        let accepted = try await cache.commitListPage(page, token: fresh, accepting: { true })
        XCTAssertEqual(accepted, .committed)

        cache.setSession(uid: nil)
        let retired = try await cache.commitListPage(page, token: fresh, accepting: { true })
        XCTAssertEqual(retired, .stale)
        await cache.fenceForSignOut()
    }

    func testResumeListHeadPreventsReplayPreviewWalkAndAllowsNewerMessages() async throws {
        let api = FakeChatAPI()
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        let old = try TimelineTestFixtures.message(id: 10, chatID: "1", senderID: 2, at: 10)
        let head = try TimelineTestFixtures.message(id: 40, chatID: "1", senderID: 2, at: 40)
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference(
                    "installed", complete: true,
                    chats: [nativeChatFixture(chat(id: "1"), latest: old)])),
        ])
        await store.refreshConversationListsAfterReconnect()
        var displayed: [MessageID] = []
        let observation = store.$state.compactMap { $0.chats.first?.lastMessage?.id }
            .removeDuplicates().sink { displayed.append($0) }
        defer { observation.cancel() }
        try await cache.resetSyncChat(chatID: "1", cursor: "base", purge: false)
        store.beginMessageSyncAttempt(1, socket: RealtimeTestSocket())
        try await store.startMessageSync()
        await api.holdNextDifferenceRequest()
        let refresh = Task { await store.refreshConversationListsAfterReconnect() }
        await api.waitForDifferenceRequest()

        let replay = try [20, 30].map {
            try TimelineTestFixtures.message(id: UInt64($0), chatID: "1", senderID: 2, at: $0)
        }
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "base", to: "caught-up",
                    changes: replay.map { .upsert(message: $0, appeared: true) })),
            currentUserID: 1)
        XCTAssertEqual(displayed, [old.id])
        for message in replay {
            let saved = try await db.cachedHistory(
                .init(chatID: "1"), position: .around(message.id))
            XCTAssertEqual(
                saved.messages.first(where: { $0.id == message.id })?.message, message.message)
        }
        await api.resumeDifferenceRequest(
            with: .success(
                difference(
                    "current", complete: true,
                    chats: [nativeChatFixture(chat(id: "1"), latest: head)])))
        await refresh.value
        XCTAssertEqual(displayed, [old.id, head.id])

        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "caught-up", to: "at-head",
                    changes: (replay + [head]).map { .upsert(message: $0, appeared: true) })),
            currentUserID: 1)
        XCTAssertEqual(displayed, [old.id, head.id])
        let newer = try TimelineTestFixtures.message(id: 50, chatID: "1", senderID: 2, at: 50)
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "at-head", to: "newer",
                    changes: [.upsert(message: newer, appeared: true)])),
            currentUserID: 1)
        try await store.applyMessageSync(
            .messageSyncReady(chatID: "1", cursor: "newer"), currentUserID: 1)
        try await store.applyMessageSync(.messageSyncResumed, currentUserID: 1)
        let live = try TimelineTestFixtures.message(id: 60, chatID: "1", senderID: 2, at: 59)
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "newer", to: "live",
                    changes: [.upsert(message: live, appeared: true)])),
            currentUserID: 1)
        XCTAssertEqual(displayed, [old.id, head.id, newer.id, live.id])
        await assertNoLegacyLists(api)
    }

    func testResumeThreadKeepsNewerBufferedReplyAndItsEditThenRedactsDeletion() async throws {
        let api = FakeChatAPI()
        let (store, _, cache, _) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        let root = try ScopeTestFixtures.thread(chatID: "1", id: 5)
        let head = try TimelineTestFixtures.message(
            id: 40, chatID: "1", senderID: 2, at: 40, fields: ["replyRootId": "5"])
        let newer = try TimelineTestFixtures.message(
            id: 50, chatID: "1", senderID: 2, at: 50, fields: ["replyRootId": "5"])
        let edited = try TimelineTestFixtures.message(
            id: 50, chatID: "1", senderID: 2, at: 50, text: "Edited reply",
            fields: ["replyRootId": "5", "isEdited": true])
        let latestThread = ThreadListItem(
            chatId: "1", chatName: root.chatName, threadRootMessage: root.threadRootMessage,
            lastReply: head.replyPreview, replyCount: 3, lastReplyAt: head.createdAt,
            unreadCount: 0, subscribedAt: root.subscribedAt, archived: false)
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference(
                    "installed", complete: true, chats: [nativeChatFixture(chat(id: "1"))],
                    threads: [nativeThreadFixture(root)])),
        ])
        await store.refreshConversationListsAfterReconnect()
        var displayed: [MessageID] = []
        let observation = store.$state.compactMap { $0.threads.first?.lastReply?.id }
            .removeDuplicates().sink { displayed.append($0) }
        defer { observation.cancel() }
        try await cache.resetSyncChat(chatID: "1", cursor: "base", purge: false)
        store.beginMessageSyncAttempt(1, socket: RealtimeTestSocket())
        try await store.startMessageSync()
        await api.holdNextDifferenceRequest()
        let refresh = Task { await store.refreshConversationListsAfterReconnect() }
        await api.waitForDifferenceRequest()
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "base", to: "replayed",
                    changes: [
                        .upsert(message: newer, appeared: true),
                        .upsert(message: edited, appeared: false),
                    ])),
            currentUserID: 1)
        XCTAssertTrue(displayed.isEmpty)
        await api.setDifferenceResults([
            .success(
                difference(
                    "current", complete: true,
                    threads: [nativeThreadFixture(latestThread, reply: head)]))
        ])
        await api.resumeDifferenceRequest(
            with: .success(
                difference(
                    "current", complete: true,
                    threads: [nativeThreadFixture(latestThread, reply: head)])))
        await refresh.value
        XCTAssertEqual(displayed, [head.id, newer.id])
        XCTAssertEqual(store.state.threads.first?.lastReply?.message, "Edited reply")
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "replayed", to: "deleted",
                    changes: [
                        .delete(messageID: newer.id, threadRootID: root.threadRootMessage.id)
                    ])),
            currentUserID: 1)
        XCTAssertEqual(store.state.threads.first?.lastReply?.id, newer.id)
        XCTAssertEqual(store.state.threads.first?.lastReply?.isDeleted, true)
        XCTAssertNil(store.state.threads.first?.lastReply?.message)
    }

    func testResumeListFailurePublishesOnlyNewestPreviewAfterReplayFinishes() async throws {
        let api = FakeChatAPI()
        let (store, _, cache, _) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        let old = try TimelineTestFixtures.message(id: 10, chatID: "1", senderID: 2, at: 10)
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference(
                    "installed", complete: true,
                    chats: [nativeChatFixture(chat(id: "1"), latest: old)])),
        ])
        await store.refreshConversationListsAfterReconnect()
        var displayed: [MessageID] = []
        let observation = store.$state.compactMap { $0.chats.first?.lastMessage?.id }
            .removeDuplicates().sink { displayed.append($0) }
        defer { observation.cancel() }
        try await cache.resetSyncChat(chatID: "1", cursor: "base", purge: false)
        store.beginMessageSyncAttempt(1, socket: RealtimeTestSocket())
        try await store.startMessageSync()
        await api.setDifferenceResults([.failure(APIError.unavailable)])
        await store.refreshConversationListsAfterReconnect()
        for (index, id) in [20, 30].enumerated() {
            let message = try TimelineTestFixtures.message(
                id: UInt64(id), chatID: "1", senderID: 2, at: id)
            try await store.applyMessageSync(
                .messageSyncBatch(
                    .init(
                        chatID: "1", from: index == 0 ? "base" : "batch-0", to: "batch-\(index)",
                        changes: [.upsert(message: message, appeared: true)])),
                currentUserID: 1)
            XCTAssertEqual(displayed, [old.id])
        }
        try await store.applyMessageSync(
            .messageSyncReady(chatID: "1", cursor: "batch-1"), currentUserID: 1)
        try await store.applyMessageSync(.messageSyncResumed, currentUserID: 1)
        XCTAssertEqual(displayed.map(\.description), ["10", "30"])
        XCTAssertTrue(store.state.chatListRefreshFailed)
        await assertNoLegacyLists(api)
    }

    func testResumeRevocationCannotRestoreBufferedPreviewAfterListRefresh() async throws {
        let api = FakeChatAPI()
        let (store, _, cache, _) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference("installed", complete: true, chats: [nativeChatFixture(chat(id: "1"))])),
        ])
        await store.refreshConversationListsAfterReconnect()
        try await cache.resetSyncChat(chatID: "1", cursor: "base", purge: false)
        store.beginMessageSyncAttempt(1, socket: RealtimeTestSocket())
        try await store.startMessageSync()
        let message = try TimelineTestFixtures.message(id: 20, chatID: "1", senderID: 2, at: 20)
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "base", to: "replayed",
                    changes: [.upsert(message: message, appeared: true)])),
            currentUserID: 1)
        try await store.applyMessageSync(.messageSyncRevoked(chatID: "1"), currentUserID: 1)
        XCTAssertTrue(store.state.chats.isEmpty)
        await api.setDifferenceResults([.success(difference("current", complete: true))])
        await store.refreshConversationListsAfterReconnect()
        try await store.applyMessageSync(.messageSyncResumed, currentUserID: 1)
        XCTAssertTrue(store.state.chats.isEmpty)
    }

    func testResumeFailedBatchCannotPublishItsBufferedPreview() async throws {
        let api = FakeChatAPI()
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        let old = try TimelineTestFixtures.message(id: 10, chatID: "1", senderID: 2, at: 10)
        await api.setDifferenceResults([
            .success(difference("B", reset: "noBaseline")),
            .success(
                difference(
                    "installed", complete: true,
                    chats: [nativeChatFixture(chat(id: "1"), latest: old)])),
        ])
        await store.refreshConversationListsAfterReconnect()
        try await cache.resetSyncChat(chatID: "1", cursor: "base", purge: false)
        store.beginMessageSyncAttempt(1, socket: RealtimeTestSocket())
        try await store.startMessageSync()
        let epoch = try await db.cacheEpoch()
        try await db.resetSyncChat(chatID: "1", cursor: "other", purge: false, epoch: epoch)
        let message = try TimelineTestFixtures.message(id: 20, chatID: "1", senderID: 2, at: 20)
        do {
            try await store.applyMessageSync(
                .messageSyncBatch(
                    .init(
                        chatID: "1", from: "base", to: "failed",
                        changes: [.upsert(message: message, appeared: true)])),
                currentUserID: 1)
            XCTFail("A failed batch must not publish its preview")
        } catch MessageSyncStreamError.checkpointMismatch {}
        await api.setDifferenceResults([.success(difference("current", complete: true))])
        await store.refreshConversationListsAfterReconnect()
        XCTAssertEqual(store.state.chats.first?.lastMessage?.id, old.id)
    }

    func testSyncOwnershipSurvivesPartialReactionUpdateInCache() async throws {
        let (store, _, cache, db) = try await makeDurableReadStore(api: FakeChatAPI())
        defer { store.reset() }
        let key = ConversationKey(chatID: "chat")
        try await cache.resetSyncChat(chatID: key.chatID, cursor: "old", purge: false)
        store.beginMessageSyncAttempt(1, socket: RealtimeTestSocket())
        try await store.startMessageSync()
        let epoch = try await db.cacheEpoch()
        let original = try TimelineTestFixtures.message(id: 10, senderID: 2, at: 10)
        try await db.cacheHistory(
            key, query: .init(), response: .init(messages: [original]), at: "old", epoch: epoch)
        let personalized = try TimelineTestFixtures.message(
            id: 10, senderID: 2, at: 10,
            fields: [
                "reactions": [
                    ["emoji": "👍", "count": 6, "reactedByMe": true],
                    ["emoji": "❤️", "count": 7, "reactedByMe": false],
                ]
            ])
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: key.chatID, from: "old", to: "new",
                    changes: [.upsert(message: personalized, appeared: false)])),
            currentUserID: 1)
        let update = try TimelineTestFixtures.message(
            id: 10, senderID: 2, at: 10,
            fields: ["reactions": [["emoji": "❤️", "count": 8], ["emoji": "👍", "count": 7]]])
        try await db.cacheChange(
            .reactions(
                .init(messageId: update.id, chatId: key.chatID, reactions: update.reactions)),
            epoch: epoch)
        let saved = try await db.cachedHistory(key)
        let reactions = try XCTUnwrap(saved.messages.first).reactions
        XCTAssertEqual(reactions.map(\.reactedByMe), [false, true])
        XCTAssertEqual(reactions.map(\.count), [8, 7])
    }

    func testSyncReadyCannotAdvanceOnFailedCommitThenVisibilityResetPurgesRows() async throws {
        let (store, _, cache, db) = try await makeDurableReadStore(api: FakeChatAPI())
        defer { store.reset() }
        let socket = RealtimeTestSocket()
        store.beginMessageSyncAttempt(1, socket: socket)
        try await cache.resetSyncChat(chatID: "chat", cursor: "old", purge: false)
        try await store.startMessageSync()
        let epoch = try await db.cacheEpoch()
        let key = ConversationKey(chatID: "chat")
        let old = try TimelineTestFixtures.message(id: 10, senderID: 2, at: 10)
        try await db.cacheHistory(
            key, query: .init(), response: .init(messages: [old]), at: "old", epoch: epoch)
        // The disk checkpoint changed since the attempt's manifest was read.
        try await db.resetSyncChat(chatID: key.chatID, cursor: "other", purge: false, epoch: epoch)
        do {
            try await store.applyMessageSync(
                .messageSyncBatch(.init(chatID: key.chatID, from: "old", to: "new", changes: [])),
                currentUserID: 1)
            XCTFail("A batch whose disk checkpoint changed must fail")
        } catch MessageSyncStreamError.checkpointMismatch {}
        do {
            try await store.applyMessageSync(
                .messageSyncReady(chatID: key.chatID, cursor: "new"), currentUserID: 1)
            XCTFail("A failed commit must not install its cursor")
        } catch MessageSyncStreamError.checkpointMismatch {}
        try await store.applyMessageSync(
            .messageSyncReset(
                chatID: key.chatID, cursor: "visible", reason: .visibilityChanged), currentUserID: 1
        )
        let saved = try await db.cachedHistory(key)
        XCTAssertTrue(saved.messages.isEmpty)
        XCTAssertFalse(saved.syncLatest)
        let manifest = try await cache.syncManifest()
        XCTAssertEqual(manifest, [.init(chatID: key.chatID, cursor: "visible")])
    }

    func testInvitationTargetResolvesOnlyAnEligibleDirectChat() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let peer = MemberSummary(uid: 2, username: "Grace", gender: 1)
        await api.setConversationPageMetadata(
            group: .init(id: "dm", myRole: .member, kind: .dm, peer: peer))
        let cases: [(String, GroupInviteDeliveryError)] = [
            (#"{"peerUid":2,"canDm":true}"#, .noDirectChat),
            (#"{"peerUid":2,"canDm":true,"dmChatId":"dm","blocking":true}"#, .blocking),
            (#"{"peerUid":2,"canDm":true,"dmChatId":"dm","blockedBy":true}"#, .blockedBy),
            (#"{"peerUid":2,"canDm":false,"dmChatId":"dm"}"#, .cannotMessage),
        ]
        for (json, expected) in cases {
            await api.setShareFriendRelationship(
                try JSONDecoder().decode(FriendRelationshipResponse.self, from: Data(json.utf8)))
            do {
                _ = try await store.groupInviteDestination(peerUID: peer.uid)
                XCTFail("An ineligible recipient must not produce a send destination")
            } catch let error as GroupInviteDeliveryError {
                XCTAssertEqual(error, expected)
            }
        }
        await api.setShareFriendRelationship(
            try JSONDecoder().decode(
                FriendRelationshipResponse.self,
                from: Data(#"{"peerUid":2,"canDm":true,"dmChatId":"dm"}"#.utf8)))
        let destination = try await store.groupInviteDestination(peerUID: peer.uid)
        XCTAssertEqual(destination.id, "dm")
        XCTAssertEqual(destination.peer?.uid, peer.uid)
        XCTAssertEqual(destination.kind, .dm)
        await api.setConversationPageMetadata(
            group: .init(
                id: "dm", myRole: .member, kind: .dm,
                peer: .init(uid: 3, username: "Other recipient", gender: 0)))
        do {
            _ = try await store.groupInviteDestination(peerUID: peer.uid)
            XCTFail("The resolved DM must belong to the intended recipient")
        } catch SpeakingWriteError.unavailable {}
        await api.setConversationPageMetadata(
            group: .init(id: "dm", myRole: .member, kind: .dm, peer: peer))
        await api.setShareFriendRelationship(
            try JSONDecoder().decode(
                FriendRelationshipResponse.self,
                from: Data(#"{"peerUid":2,"canDm":false,"dmChatId":"dm"}"#.utf8)))
        do {
            try await store.sendGroupInvite(
                body: .init(
                    sourceChatId: "group", inviteId: "invite", destinationChatId: "dm",
                    clientGeneratedId: "denied"), intendedRecipientUID: peer.uid)
            XCTFail("Dispatch must recheck a relationship changed after confirmation")
        } catch GroupInviteDeliveryError.cannotMessage {}
        let sends = await api.recordedInviteSendBodies()
        XCTAssertTrue(sends.isEmpty)
    }

    func testInvitationCardRetryReusesCreatedInviteAndIdempotencyKey() async throws {
        for (type, membership) in [
            (GroupInviteType.generic, false), (.targeted, false), (.generic, true),
        ] {
            let api = FakeChatAPI()
            let store = try inviteStore(api, uid: 2)
            defer { store.reset() }
            await api.setConversationPageMetadata(
                group: .init(id: "group", myRole: .admin, kind: .group))
            let creation = Task {
                try await store.createGroupInvite(
                    body: .init(
                        chatId: "group", inviteType: type,
                        targetUid: type == .targeted ? 1 : nil,
                        requirement: membership ? .chatMembership(chatId: "prerequisite") : nil))
            }
            await api.waitForInviteCreateRequests(1)
            await api.finishInviteCreate(
                0, with: .success(try invitePreview(type: type, membership: membership).invite))
            let invite = try await creation.value
            let destination: ChatListItem
            if membership {
                await api.setConversationPageMetadata(
                    group: .init(
                        id: "prerequisite", myRole: .member, kind: .group,
                        effectiveSpeakingMode: .unrestricted))
                destination = try await store.groupInviteDestination(chatID: "prerequisite")
            } else {
                await api.setConversationPageMetadata(
                    group: .init(
                        id: "dm", myRole: .member, kind: .dm,
                        peer: .init(uid: 1, username: "Recipient", gender: 0)))
                await api.setShareFriendRelationship(
                    try JSONDecoder().decode(
                        FriendRelationshipResponse.self,
                        from: Data(#"{"peerUid":1,"canDm":true,"dmChatId":"dm"}"#.utf8)))
                destination = try await store.groupInviteDestination(peerUID: 1)
            }
            let attempt = GroupInviteSendAttempt(invite: invite, destination: destination)
            do {
                try await store.sendGroupInvite(
                    body: attempt.body, intendedRecipientUID: type == .targeted ? 1 : nil)
                XCTFail("The configured first send fails after invitation creation")
            } catch APIError.unavailable {}
            let message = try TimelineTestFixtures.message(id: 42, chatID: destination.id, at: 42)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try JSONSerialization.data(withJSONObject: [
                "invite": JSONSerialization.jsonObject(with: encoder.encode(invite)),
                "message": JSONSerialization.jsonObject(with: encoder.encode(message)),
            ])
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            await api.setInviteSendResult(
                .success(try decoder.decode(SendGroupInviteResponse.self, from: data)))
            try await store.sendGroupInvite(
                body: attempt.body, intendedRecipientUID: type == .targeted ? 1 : nil)
            let creates = await api.recordedInviteCreateBodies()
            let sends = await api.recordedInviteSendBodies()
            let plainMessages = await api.sentMessageRequests
            XCTAssertEqual(creates.count, 1)
            XCTAssertEqual(creates.first?.inviteType, type)
            XCTAssertEqual(sends.map(\.inviteId), [invite.id, invite.id])
            XCTAssertEqual(sends.map(\.destinationChatId), [destination.id, destination.id])
            XCTAssertEqual(
                sends.map(\.clientGeneratedId),
                [attempt.clientGeneratedID, attempt.clientGeneratedID])
            XCTAssertTrue(
                plainMessages.isEmpty, "Invitation cards must use the invitation operation")
        }
    }

    func testInvitationDestinationsRejectSpeakingRestrictionsAndCancellation() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        for mode in [SpeakingMode.readOnly, .repliesOnly] {
            await api.setConversationPageMetadata(
                group: .init(
                    id: "prerequisite", myRole: .member, kind: .group,
                    effectiveSpeakingMode: mode))
            do {
                _ = try await store.groupInviteDestination(chatID: "prerequisite")
                XCTFail("An invitation card is a main message, not a reply")
            } catch SpeakingWriteError.restricted(let actual) {
                XCTAssertEqual(actual, mode)
            }
        }
        store.currentUserProfile = store.currentUserProfile?.withGroupChatWriteRestriction(true)
        await api.setConversationPageMetadata(
            group: .init(id: "prerequisite", myRole: .admin, kind: .group))
        do {
            _ = try await store.groupInviteDestination(chatID: "prerequisite")
            XCTFail("Even administrators must obey the account's group-write restriction")
        } catch SpeakingWriteError.groupChatWriteRestricted {}
        store.currentUserProfile = store.currentUserProfile?.withGroupChatWriteRestriction(false)
        await api.setConversationPageMetadata(
            group: .init(id: "prerequisite", myRole: nil, kind: .group))
        do {
            _ = try await store.groupInviteDestination(chatID: "prerequisite")
            XCTFail("A nonmember cannot send to the prerequisite group")
        } catch SpeakingWriteError.unavailable {}
        let cancelled = Task {
            try await store.sendGroupInvite(
                body: .init(
                    sourceChatId: "group", inviteId: "invite",
                    destinationChatId: "prerequisite", clientGeneratedId: "cancelled"))
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("Cancellation must not dispatch an invitation")
        } catch is CancellationError {}
        let sends = await api.recordedInviteSendBodies()
        XCTAssertTrue(sends.isEmpty)
    }

    func testGroupEditDraftSendsOnlyChangedFieldsInOneUpdate() throws {
        var draft = GroupEditDraft(name: "Original", description: "Overview")
        XCTAssertNil(draft.update(avatarImageID: nil))
        let photo = try XCTUnwrap(draft.update(avatarImageID: "photo"))
        XCTAssertNil(photo.name)
        XCTAssertNil(photo.description)
        XCTAssertEqual(photo.avatarImageId, "photo")

        draft.name = "  "
        XCTAssertNil(draft.update(avatarImageID: "photo"))
        draft.name = " Original "
        XCTAssertNil(draft.update(avatarImageID: nil))
        draft.description = ""
        let cleared = try XCTUnwrap(draft.update(avatarImageID: nil))
        XCTAssertEqual(cleared.description, "")
        XCTAssertNil(cleared.name)
        XCTAssertNil(cleared.avatarImageId)

        draft.name = " Revised "
        let all = try XCTUnwrap(draft.update(avatarImageID: "photo"))
        XCTAssertEqual(all.name, "Revised")
        XCTAssertEqual(all.description, "")
        XCTAssertEqual(all.avatarImageId, "photo")
    }

    func testNativeGroupSaveRetriesAllEditsAndExitsOnlyAfterSuccess() async throws {
        let api = FakeChatAPI()
        let initial = GroupInfoResponse(
            id: "group", name: "Saved name", description: "Saved description",
            myRole: .admin, kind: .group, speakingMode: .unrestricted)
        await api.setConversationPageMetadata(group: initial)
        let store = try inviteStore(api)
        defer { store.reset() }
        _ = try await store.groupInfo(chatID: "group")
        var draft = GroupEditDraft(name: "Saved name", description: "Saved description")
        draft.name = "New name"
        draft.description = "Unsaved description"
        var exits = 0

        @MainActor
        func submit() async throws {
            try await draft.submit(
                to: store, chatID: initial.id, avatarImageID: "uploaded-photo",
                authorized: { true }, onSuccess: { exits += 1 })
        }

        let firstAttempt = Task { try await submit() }
        await api.waitForGroupUpdateRequests(1)
        XCTAssertEqual(exits, 0)
        await api.finishGroupUpdate(0, with: .failure(APIError.unavailable))
        do {
            try await firstAttempt.value
            XCTFail("The failed update must leave the draft available for retry")
        } catch APIError.unavailable {}
        XCTAssertEqual(exits, 0)
        XCTAssertTrue(draft.hasChanges)

        let retry = Task { try await submit() }
        await api.waitForGroupUpdateRequests(2)
        XCTAssertEqual(exits, 0)
        await api.finishGroupUpdate(
            1,
            with: .success(
                .init(
                    id: "group", name: "New name", description: "Unsaved description",
                    myRole: .admin, kind: .group, speakingMode: .unrestricted)))
        try await retry.value
        XCTAssertEqual(exits, 1)
        let writes = await api.recordedGroupUpdateBodies()
        XCTAssertEqual(writes.map(\.name), ["New name", "New name"])
        XCTAssertEqual(writes.map(\.description), ["Unsaved description", "Unsaved description"])
        XCTAssertEqual(writes.map(\.avatarImageId), ["uploaded-photo", "uploaded-photo"])
    }

    #if os(macOS)
        private func formControls(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { formControls(in: $0) }
        }

        private func captureForm(_ view: NSView, name: String) throws {
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let image = NSImage(size: view.bounds.size)
            image.addRepresentation(bitmap)
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        func testNativeInspectorResizeRetainsDirtyEditorUntilConfirmedExit() async throws {
            let api = FakeChatAPI()
            let info = GroupInfoResponse(
                id: "group", name: "Saved name", myRole: .admin, kind: .group)
            await api.setConversationPageMetadata(group: info)
            let store = try inviteStore(api)
            defer { store.reset() }
            _ = try await store.groupInfo(chatID: "group")
            let exitGuard = FormExitGuard()
            let owner = UUID()
            var showsEditor = true
            func surface(frozen: Bool) -> some View {
                ChatInspectorLayout(isPresented: .constant(true), freezesPresentation: frozen) {
                    Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                } inspector: {
                    NavigationStack {
                        if showsEditor {
                            GroupEditingView(
                                store: store, exitGuard: exitGuard, exitOwner: owner, info: info,
                                onBack: {})
                        } else {
                            GroupInfoView(
                                chat: .init(
                                    id: "group", name: "Saved name", unreadCount: 0,
                                    archived: false, kind: .group),
                                currentUserID: 1, store: store, exitGuard: exitGuard,
                                onLeave: {}, onSearch: {}, isInspector: true)
                        }
                    }
                }
                .formDiscardConfirmation(exitGuard)
            }
            let host = NSHostingController(rootView: surface(frozen: false))
            host.sizingOptions = []
            host.view.frame = CGRect(x: 0, y: 0, width: 1400, height: 850)
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 1400, height: 850),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            window.setContentSize(NSSize(width: 1400, height: 850))
            window.makeKeyAndOrderFront(nil)
            let observation = exitGuard.$isProtected.dropFirst().sink { protected in
                DispatchQueue.main.async { host.rootView = surface(frozen: protected) }
            }
            defer {
                observation.cancel()
                window.contentViewController = nil
                window.close()
            }
            try await Task.sleep(for: .milliseconds(200))
            let field = try XCTUnwrap(
                formControls(in: host.view).compactMap { $0 as? NSTextField }
                    .first { $0.isEditable && $0.stringValue == "Saved name" })
            field.stringValue = "Draft survives resizing"
            field.delegate?.controlTextDidChange?(
                Notification(name: NSControl.textDidChangeNotification, object: field))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(exitGuard.isProtected)
            window.setContentSize(NSSize(width: 750, height: 850))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(
                window.sheets.isEmpty, "A dirty inline form must not migrate to a new sheet")
            XCTAssertTrue(formControls(in: host.view).contains { $0 === field })
            XCTAssertEqual(field.stringValue, "Draft survives resizing")
            try captureForm(host.view, name: "Narrow inspector preserves the mounted dirty draft")
            exitGuard.requestExit {
                showsEditor = false
                exitGuard.unregister(owner: owner)
                host.rootView = surface(frozen: false)
            }
            exitGuard.confirmDiscard()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(exitGuard.isProtected)
            XCTAssertFalse(
                window.sheets.isEmpty, "The latest narrow layout applies after permitted exit")
            let writes = await api.recordedGroupUpdateBodies()
            XCTAssertTrue(writes.isEmpty, "Discard must not save the group")
        }

    #endif

    func testDirectoryInvitationDetectionMatchesGeneratedCodesAndApplicationOrigin() throws {
        for value in ["abcdefgh", "ABC123def456", "12345678"] {
            XCTAssertEqual(GroupInviteLink.code(from: value), value)
        }
        for value in [
            "https://chahua.app/chats/join/abcdefgh",
            "https://chahua.app:443/chats/join/abcdefgh/",
            "/chats/join/abcdefgh?source=search#preview",
            "https://chahua.app/chats/join/%61bcdefgh",
        ] {
            XCTAssertEqual(GroupInviteLink.code(from: value), "abcdefgh")
        }
        for value in [
            "https://other.app/chats/join/abcdefgh",
            "//other.app/chats/join/abcdefgh",
            "http://chahua.app/chats/join/abcdefgh",
            "https://chahua.app:444/chats/join/abcdefgh",
            "https://user@chahua.app/chats/join/abcdefgh",
            "/chats//join/abcdefgh", "/chats/join/abc%2Fdef", "/chats/join/abcdefgh/extra",
        ] {
            XCTAssertNil(GroupInviteLink.code(from: value), value)
        }
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = DirectorySearchModel(currentUserID: 1, store: store)
        model.start()
        defer { model.stop() }
        for value in [
            "short", "abcdefghijklm", "eight---", "你好你好你好你好",
            "https://other.app/chats/join/abcdefgh",
        ] {
            model.search(value)
            XCTAssertNil(model.inviteCode, value)
        }
        model.search("abcdefgh")
        XCTAssertEqual(model.inviteCode, "abcdefgh")
        model.search("/chats/join/short")
        XCTAssertEqual(
            model.inviteCode, "short", "Explicit links need not resemble generated codes")
    }

    func testDirectoryInvitationOutcomesPreserveHealthyResults() async throws {
        let outcomes: [(String, Int, DirectorySearchModel.InviteIssue?)] = [
            ("abcdefgh", 404, nil),
            ("abcdefgh", 400, nil),
            ("/chats/join/abcdefgh", 404, DirectorySearchModel.InviteIssue.missing),
            ("/chats/join/abcdefgh", 400, .invalid),
            ("abcdefgh", 410, .inactive),
            ("/chats/join/abcdefgh", 503, nil),
        ]
        for (query, status, issue) in outcomes {
            let api = FakeChatAPI()
            let store = try inviteStore(api)
            defer { store.reset() }
            let model = DirectorySearchModel(currentUserID: 1, store: store)
            model.start()
            defer { model.stop() }
            model.search(query)
            await api.waitForInviteCardRequests(1)
            await api.finishInviteCard(
                0, with: .failure(APIError.invalidResponse(statusCode: status)))
            try await settleDirectory(model)
            XCTAssertEqual(model.inviteIssue, issue)
            XCTAssertEqual(model.invitePhase, status == 503 ? .failed : .loaded)
            XCTAssertEqual(model.people.map(\.uid), [42])
            XCTAssertEqual(model.groups.map(\.id), ["directory-group"])
            XCTAssertEqual(model.peoplePhase, .loaded)
            XCTAssertEqual(model.groupsPhase, .loaded)
            XCTAssertFalse(model.canOpenInvite("abcdefgh"))
            let redemptions = await api.recordedInviteRedeemCodes()
            XCTAssertTrue(redemptions.isEmpty)
        }
    }

    func testDirectoryInvitationPreviewOpensExistingJoinFlowWithoutRedeeming() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = DirectorySearchModel(currentUserID: 1, store: store)
        model.start()
        defer { model.stop() }
        model.search("https://chahua.app/chats/join/abcdefgh")
        await api.waitForInviteCardRequests(1)
        await api.finishInviteCard(0, with: .success(try invitePreview(code: "abcdefgh").chat))
        try await settleDirectory(model)
        let code = try XCTUnwrap(model.inviteCode)
        XCTAssertEqual(model.invite?.name, "Preview")
        let eligibilityReads = await api.recordedInvitePreviewCodes()
        XCTAssertTrue(eligibilityReads.isEmpty)
        XCTAssertTrue(model.canOpenInvite(code))
        let join = JoinGroupModel(store: store, initialCode: code)
        XCTAssertEqual(join.parsedCode, "abcdefgh")
        XCTAssertFalse(join.canSubmit, "Joining still requires the existing join flow's preview")
        let writes = await api.recordedInviteRedeemCodes()
        XCTAssertTrue(writes.isEmpty)
    }

    func testDirectoryInvitationRetryAndLateResponsesRespectQueryAndAccount() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = DirectorySearchModel(currentUserID: 1, store: store)
        model.start()
        defer { model.stop() }
        model.search("abcdefgh")
        await api.waitForInviteCardRequests(1)
        model.search("ijklmnop")
        await api.waitForInviteCardRequests(2)
        await api.finishInviteCard(1, with: .failure(APIError.unavailable))
        try await settleDirectory(model)
        XCTAssertEqual(model.invitePhase, .failed)
        model.retryInvite()
        await api.waitForInviteCardRequests(3)
        await api.finishInviteCard(2, with: .success(try invitePreview(code: "ijklmnop").chat))
        try await settleDirectory(model)
        await api.finishInviteCard(
            0, with: .success(.init(id: "old", name: "Old group", kind: .group)))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(model.invite?.name, "Preview")
        XCTAssertTrue(model.canOpenInvite("ijklmnop"))
        model.search("qrstuvwx")
        await api.waitForInviteCardRequests(4)
        store.currentUserProfile = nil
        await api.finishInviteCard(3, with: .success(try invitePreview(code: "qrstuvwx").chat))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(model.isAvailable)
        XCTAssertNil(model.invite)
        XCTAssertNil(model.inviteIssue)
        XCTAssertFalse(model.canOpenInvite("qrstuvwx"))
    }

    func testDirectoryUsersOnlyDoesNotResolveInvitations() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = DirectorySearchModel(
            currentUserID: 1, store: store, includesGroups: false, includesInvites: false)
        model.start()
        defer { model.stop() }
        model.search("https://chahua.app/chats/join/abcdefgh")
        try await settleDirectory(model)
        XCTAssertEqual(model.people.map(\.uid), [42])
        XCTAssertTrue(model.groups.isEmpty)
        XCTAssertNil(model.inviteCode)
        let cards = await api.recordedInviteCardCodes()
        XCTAssertTrue(cards.isEmpty)
        let reads = await api.recordedInvitePreviewCodes()
        XCTAssertTrue(reads.isEmpty)
    }

    private func settleDirectory(_ model: DirectorySearchModel) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.peoplePhase == .loading || model.groupsPhase == .loading
            || model.invitePhase == .loading
        {
            guard ContinuousClock.now < deadline else {
                XCTFail("Directory search did not settle")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func invitePreview(
        code: String = "code", canJoin: Bool = true, member: Bool = false,
        used: Bool = false, expired: Bool = false, revoked: Bool = false,
        type: GroupInviteType = .targeted, membership: Bool = false,
        canApply: Bool = false, question: String? = nil, status: InviteJoinRequestStatus? = nil
    ) throws -> GroupInvitePreview {
        var invite: [String: Any] = [
            "id": "invite-\(code)", "chatId": "group", "code": code,
            "createdAt": "2026-01-01T00:00:00Z", "inviteType": type.rawValue,
        ]
        if type == .targeted { invite["targetUid"] = 1 }
        invite["requiresApproval"] = canApply || status != nil
        invite["approvalQuestion"] = question
        if membership {
            invite["requiredChatId"] = "prerequisite"
            invite["requirement"] = ["type": "chatMembership", "chatId": "prerequisite"]
        }
        if used { invite["usedAt"] = "2026-01-02T00:00:00Z" }
        if expired { invite["expiresAt"] = "2000-01-01T00:00:00Z" }
        if revoked { invite["revokedAt"] = "2026-01-02T00:00:00Z" }
        let data = try JSONSerialization.data(withJSONObject: [
            "alreadyMember": member, "canJoin": canJoin, "canApply": canApply,
            "requestStatus": status?.rawValue as Any,
            "chat": [
                "id": "group", "name": "Preview", "kind": "group",
                "createdAt": "2025-03-04T00:00:00Z", "speakingMode": "repliesOnly",
            ],
            "invite": invite,
        ])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(GroupInvitePreview.self, from: data)
    }

    private func inviteStore(_ api: FakeChatAPI, uid: Int32 = 1) throws -> ChatStore {
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                """
                {"uid":\(uid),"username":"Account \(uid)","gender":0,"stickerPackOrder":[],"permissions":[]}
                """.utf8))
        return store
    }

    func testNativeInvitationPreviewShowsDeniedMemberAndInactiveStates() async throws {
        for (name, preview) in [
            ("Eligible", try invitePreview()),
            ("Denied", try invitePreview(canJoin: false)),
            ("Used member", try invitePreview(canJoin: false, member: true, used: true)),
            ("Expired", try invitePreview(expired: true)),
            ("Revoked", try invitePreview(revoked: true)),
        ] {
            let api = FakeChatAPI()
            let store = try inviteStore(api)
            defer { store.reset() }
            var navigated = false
            let root = NavigationStack {
                JoinGroupView(
                    store: store, exitGuard: FormExitGuard(), initialCode: "code",
                    onOpenChat: { _ in navigated = true })
            }
            #if os(macOS)
                let host = NSHostingController(rootView: root.frame(width: 560, height: 700))
                host.view.frame = CGRect(x: 0, y: 0, width: 560, height: 700)
                let window = NSWindow(
                    contentRect: CGRect(x: 0, y: 0, width: 560, height: 700),
                    styleMask: [.titled], backing: .buffered, defer: false)
                window.animationBehavior = .none
                window.isReleasedWhenClosed = false
                window.contentViewController = host
                window.makeKeyAndOrderFront(nil)
                defer {
                    window.contentViewController = nil
                    window.close()
                }
            #else
                let scene = try XCTUnwrap(
                    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let host = UIHostingController(rootView: root)
                let window = UIWindow(windowScene: scene)
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer {
                    window.isHidden = true
                    window.rootViewController = nil
                }
            #endif
            await api.waitForInvitePreviewRequests(1)
            await api.finishInvitePreview(0, with: .success(preview))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(navigated)
            let redemptions = await api.recordedInviteRedeemCodes()
            XCTAssertTrue(redemptions.isEmpty)
            #if os(macOS)
                host.view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(
                    host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
                host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
                let image = NSImage(size: host.view.bounds.size)
                image.addRepresentation(bitmap)
            #else
                host.view.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
            #endif
            let attachment = XCTAttachment(image: image)
            attachment.name = "Invitation preview — \(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testJoinInvalidInputClearsPreviousPermissionAndRestrictedErrorsFailClosed() async throws {
        for status in [400, 404, 410, 403] {
            let api = FakeChatAPI()
            let store = try inviteStore(api)
            defer { store.reset() }
            let model = JoinGroupModel(store: store, initialCode: "code")
            let lookup = Task { await model.loadPreview() }
            await api.waitForInvitePreviewRequests(1)
            await api.finishInvitePreview(
                0, with: .failure(APIError.invalidResponse(statusCode: status)))
            await lookup.value
            XCTAssertFalse(model.canSubmit)
            XCTAssertFalse(model.canRetryPreview)
            XCTAssertNotNil(model.error)
            XCTAssertEqual(model.input, "code")
            model.input = "https://host/not-an-invitation"
            await model.loadPreview()
            XCTAssertNil(model.preview)
            XCTAssertNil(model.error)
            XCTAssertFalse(model.canSubmit)
            let reads = await api.recordedInvitePreviewCodes()
            XCTAssertEqual(reads, ["code"])
            model.cancel()
        }
    }

    func testInviteApprovalAnswerUsesServerScalarLimitAndNeverRedeems() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = JoinGroupModel(store: store, initialCode: "code")
        let lookup = Task { await model.loadPreview() }
        await api.waitForInvitePreviewRequests(1)
        await api.finishInvitePreview(
            0,
            with: .success(
                try invitePreview(
                    canJoin: false, type: .generic, canApply: true, question: "Why?",
                    status: .rejected)))
        await lookup.value
        model.verificationMessage = "  \n "
        XCTAssertFalse(model.canSubmit)
        let answer = String(repeating: "e\u{301}", count: 100)
        model.verificationMessage = answer + "x"
        XCTAssertFalse(model.canSubmit)
        model.verificationMessage = " \(answer)\n"
        XCTAssertTrue(model.canSubmit)
        XCTAssertTrue(model.isDirty)
        let result = await model.submit()
        XCTAssertNil(result)
        XCTAssertEqual(model.preview?.requestStatus, .pending)
        XCTAssertFalse(model.canSubmit)
        XCTAssertFalse(model.isDirty)
        XCTAssertTrue(model.verificationMessage.isEmpty)
        let applications = await api.inviteApplications
        XCTAssertEqual(applications, [answer])
        let writes = await api.recordedInviteRedeemCodes()
        XCTAssertTrue(writes.isEmpty)
    }

    func testInviteReviewRefreshCannotResurrectDecisionsOrRevokedRows() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = GroupInviteReviewModel(store: store, chatID: "group")
        let request =
            #"{"id":"1","inviteId":"invite-code","chatId":"group","applicantUid":2,"status":"pending","createdAt":0}"#
        let page = try JSONDecoder().decode(
            InviteJoinRequestsPage.self,
            from: Data(
                #"{"requests":[\#(request),\#(request)],"nextCursor":"page2"}"#.utf8))
        let initial = Task { await model.load() }
        await api.waitForJoinRequestPage()
        await api.finishJoinRequestPage(page)
        await initial.value
        XCTAssertEqual(model.rows.map(\.id), ["1"])
        let refresh = Task { await model.load() }
        await api.waitForJoinRequestPage()
        await model.decide("1", .approve)
        await api.finishJoinRequestPage(page)
        await refresh.value
        XCTAssertTrue(model.rows.isEmpty)
        let next = Task { await model.load(more: true) }
        await api.waitForJoinRequestPage()
        model.invalidate()
        await api.finishJoinRequestPage(page)
        await next.value
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertNil(model.cursor)
    }

    func testInviteInboxDoesNotRestoreRemovedGroupsFromPendingSnapshot() async throws {
        let response = try JSONDecoder().decode(
            [PendingInviteChat].self,
            from: Data(
                #"[{"chatId":"42","chatName":"Lost","count":3},{"chatId":"43","chatName":"Kept","count":1}]"#
                    .utf8))
        var resume: CheckedContinuation<[PendingInviteChat], Never>?
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let inbox = JoinRequestInbox {
            await withCheckedContinuation {
                resume = $0
                signal.yield(())
            }
        }
        inbox.setAccount(1)
        inbox.acceptRole(.admin, chatID: "42")
        inbox.acceptRole(.admin, chatID: "43")
        inbox.setConnected(true)
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        inbox.remove("42")
        let (updates, received) = AsyncStream.makeStream(of: [String].self)
        let observation = inbox.$chats.dropFirst().sink { chats in received.yield(chats.map(\.id)) }
        defer { observation.cancel() }
        resume?.resume(returning: response)
        var values = updates.makeAsyncIterator()
        let ids = await values.next()
        XCTAssertEqual(ids, ["43"])
        XCTAssertEqual(inbox.count(for: "42"), 0)
        inbox.setAccount(2)
        XCTAssertTrue(inbox.chats.isEmpty)
        XCTAssertFalse(inbox.mayManage("43"))
    }

    func testManagedGroupHintsAreScopedToAccountAndServer() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = JoinRequestInbox(defaults: defaults, namespace: "server") { [] }
        inbox.setAccount(1)
        inbox.acceptRole(.admin, chatID: "42")
        inbox.setAccount(2)
        XCTAssertFalse(inbox.mayManage("42"))
        inbox.setAccount(1)
        XCTAssertTrue(inbox.mayManage("42"))
        let other = JoinRequestInbox(defaults: defaults, namespace: "other") { [] }
        other.setAccount(1)
        XCTAssertFalse(other.mayManage("42"))
        inbox.acceptRole(.member, chatID: "42")
        inbox.setAccount(nil)
        inbox.setAccount(1)
        XCTAssertFalse(inbox.mayManage("42"))
    }

    func testInvitationCreationResetsDirtyExpiryOnlyAfterSuccess() async throws {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(
            group: .init(id: "group", myRole: .admin, kind: .group))
        let store = try inviteStore(api)
        defer { store.reset() }
        let draft = GroupInvitationDraft()
        XCTAssertEqual(draft.lifetime, .week)
        XCTAssertFalse(draft.isDirty)
        draft.lifetime = .day
        let first = Task { try await draft.create(store: store, chatID: "group") }
        await api.waitForInviteCreateRequests(1)
        XCTAssertTrue(draft.isDirty)
        await api.finishInviteCreate(0, with: .failure(APIError.unavailable))
        do {
            _ = try await first.value
            XCTFail("Creation should fail and retain the draft")
        } catch APIError.unavailable {}
        XCTAssertTrue(draft.isDirty)
        XCTAssertEqual(draft.lifetime, .day)
        let retry = Task { try await draft.create(store: store, chatID: "group") }
        await api.waitForInviteCreateRequests(2)
        await api.finishInviteCreate(1, with: .success(try invitePreview().invite))
        _ = try await retry.value
        XCTAssertFalse(draft.isDirty)
        XCTAssertEqual(draft.lifetime, .week)
        let writes = await api.recordedInviteCreateBodies()
        XCTAssertEqual(writes.count, 2)
        XCTAssertTrue(writes.allSatisfy { $0.expiresAt != nil })
        let sends = await api.recordedInviteSendBodies()
        XCTAssertTrue(sends.isEmpty, "Creating an invitation must never send a message")
    }

    func testInvitationExpiryPresetsStartWhenTheLinkIsCreated() {
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let custom = created.addingTimeInterval(90)
        XCTAssertEqual(
            InviteLifetime.day.endDate(from: created, custom: custom),
            created.addingTimeInterval(86_400))
        XCTAssertEqual(
            InviteLifetime.week.endDate(from: created, custom: custom),
            created.addingTimeInterval(604_800))
        XCTAssertEqual(InviteLifetime.custom.endDate(from: created, custom: custom), custom)
        XCTAssertNil(InviteLifetime.never.endDate(from: created, custom: custom))
    }

    func testInviteDraftDoesNotRouteAnyOfToAnOptionalGroup() throws {
        var rules = GroupInviteRules()
        rules.membership = true
        rules.group = try JSONDecoder().decode(
            SocialGroupSummary.self, from: Data(#"{"id":"42","name":"Other"}"#.utf8))
        rules.matchAny = true
        XCTAssertEqual(rules.requirement, .chatMembership(chatId: "42"))
        XCTAssertEqual(rules.directGroupID, "42")
        rules.readAccess = true
        rules.medals = true
        XCTAssertFalse(rules.isValid)
        rules.medalIDs = [8, 3]
        let conditions: [InviteRequirement] = [
            .chatMembership(chatId: "42"), .minimumReadAccess(minimum: 0),
            .medals(medalIds: [3, 8]),
        ]
        XCTAssertTrue(rules.isValid)
        XCTAssertEqual(rules.requirement, .anyOf(rules: conditions))
        XCTAssertNil(rules.directGroupID)
        rules.matchAny = false
        XCTAssertEqual(rules.requirement, .allOf(rules: conditions))
        XCTAssertEqual(rules.directGroupID, "42")
        rules.approval = true
        rules.asksQuestion = true
        rules.question = " \n "
        XCTAssertFalse(rules.isValid)
        rules.question = String(repeating: "e\u{301}", count: 50) + "x"
        XCTAssertFalse(rules.isValid)
    }

    func testJoinPreviewDenialsNeverRedeemAndUsedMembersOpenWithoutWrite() async throws {
        for preview in [
            try invitePreview(canJoin: false),
            try invitePreview(expired: true),
            try invitePreview(revoked: true),
            try invitePreview(canJoin: false, used: true),
            try invitePreview(canJoin: false, member: true, used: true),
        ] {
            let api = FakeChatAPI()
            let store = try inviteStore(api)
            defer { store.reset() }
            let model = JoinGroupModel(store: store, initialCode: "code")
            let lookup = Task { await model.loadPreview() }
            await api.waitForInvitePreviewRequests(1)
            await api.finishInvitePreview(0, with: .success(preview))
            await lookup.value
            let shouldOpen = preview.alreadyMember
            XCTAssertEqual(model.canSubmit, shouldOpen)
            let result = await model.submit()
            XCTAssertEqual(result?.id, shouldOpen ? "group" : nil)
            let writes = await api.recordedInviteRedeemCodes()
            XCTAssertTrue(writes.isEmpty)
            XCTAssertEqual(model.completed, shouldOpen)
            model.cancel()
        }
    }

    func testJoinEligiblePreviewRedeemsExactlyOnceAndRetainsInputDuringWrite() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = JoinGroupModel(store: store, initialCode: "code")
        let lookup = Task { await model.loadPreview() }
        await api.waitForInvitePreviewRequests(1)
        await api.finishInvitePreview(0, with: .success(try invitePreview()))
        await lookup.value
        XCTAssertTrue(model.canSubmit)
        let submit = Task { await model.submit() }
        await api.waitForInviteRedeemRequests(1)
        XCTAssertEqual(model.input, "code")
        XCTAssertTrue(model.isSubmitting)
        let duplicate = await model.submit()
        XCTAssertNil(duplicate)
        await api.finishInviteRedemption(0, with: .success(.init(id: "group", kind: .group)))
        let result = await submit.value
        XCTAssertEqual(result?.id, "group")
        XCTAssertTrue(model.completed)
        let writes = await api.recordedInviteRedeemCodes()
        XCTAssertEqual(writes, ["code"])
        model.cancel()
    }

    func testJoinLatePreviewCannotReplaceNewCodeOrAccount() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = JoinGroupModel(store: store, initialCode: "old")
        let old = Task { await model.loadPreview() }
        await api.waitForInvitePreviewRequests(1)
        model.input = "new"
        let new = Task { await model.loadPreview() }
        await api.waitForInvitePreviewRequests(2)
        await api.finishInvitePreview(1, with: .success(try invitePreview(code: "new")))
        await new.value
        await api.finishInvitePreview(0, with: .success(try invitePreview(code: "old")))
        await old.value
        XCTAssertEqual(model.preview?.invite.code, "new")
        XCTAssertTrue(model.canSubmit)
        store.reset()
        XCTAssertFalse(model.canSubmit)
        let result = await model.submit()
        XCTAssertNil(result)
        let writes = await api.recordedInviteRedeemCodes()
        XCTAssertTrue(writes.isEmpty)
        model.cancel()
    }

    func testJoinSessionReplacementRejectsHeldPreview() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = JoinGroupModel(store: store, initialCode: "code")
        let lookup = Task { await model.loadPreview() }
        await api.waitForInvitePreviewRequests(1)
        store.reset()
        await api.finishInvitePreview(0, with: .success(try invitePreview()))
        await lookup.value
        XCTAssertNil(model.preview)
        XCTAssertFalse(model.canSubmit)
        model.cancel()
    }

    func testJoinForbiddenAndConflictRefreshEligibilityWithoutSecondRedemption() async throws {
        for status in [403, 409] {
            let api = FakeChatAPI()
            let store = try inviteStore(api)
            defer { store.reset() }
            let model = JoinGroupModel(store: store, initialCode: "code")
            let lookup = Task { await model.loadPreview() }
            await api.waitForInvitePreviewRequests(1)
            await api.finishInvitePreview(0, with: .success(try invitePreview()))
            await lookup.value
            let submit = Task { await model.submit() }
            await api.waitForInviteRedeemRequests(1)
            await api.finishInviteRedemption(
                0, with: .failure(APIError.invalidResponse(statusCode: status)))
            await api.waitForInvitePreviewRequests(2)
            await api.finishInvitePreview(1, with: .success(try invitePreview(canJoin: false)))
            let result = await submit.value
            XCTAssertNil(result)
            XCTAssertFalse(model.canSubmit)
            XCTAssertEqual(model.input, "code")
            let writes = await api.recordedInviteRedeemCodes()
            XCTAssertEqual(writes, ["code"])
            model.cancel()
        }
    }

    func testJoinTransientPreviewFailureRetainsInputAndRetryRestoresEligibility() async throws {
        let api = FakeChatAPI()
        let store = try inviteStore(api)
        defer { store.reset() }
        let model = JoinGroupModel(store: store, initialCode: "code")
        let lookup = Task { await model.loadPreview() }
        await api.waitForInvitePreviewRequests(1)
        await api.finishInvitePreview(0, with: .failure(APIError.unavailable))
        await lookup.value
        XCTAssertEqual(model.input, "code")
        XCTAssertFalse(model.canSubmit)
        XCTAssertTrue(model.canRetryPreview)
        let retry = Task { await model.retryPreview() }
        await api.waitForInvitePreviewRequests(2)
        await api.finishInvitePreview(1, with: .success(try invitePreview()))
        await retry.value
        XCTAssertTrue(model.canSubmit)
        XCTAssertNil(model.error)
        model.cancel()
    }

    func testMembershipVisibilityPrunesOnlyGroupRootAnnouncementsAndRestoresHistory() async throws {
        let base = try TimelineTestFixtures.message(id: 1, at: 1)
        func message(
            _ id: UInt64, chatID: String = "group", kind: SystemMessageKind? = nil,
            threadID: String? = nil
        ) -> MessageResponse {
            .init(
                id: MessageID(id), chatId: chatID, clientGeneratedId: "policy-\(chatID)-\(id)",
                messageType: kind == nil ? .text : .system, sender: base.sender,
                createdAt: base.createdAt.addingTimeInterval(TimeInterval(id)),
                message: "Message \(id)", replyRootId: threadID, systemKind: kind)
        }
        let rootMessages = [
            message(1), message(2, kind: .memberJoined), message(3, kind: .memberLeft),
            message(4, kind: .memberAdded), message(5, kind: .memberRemoved),
            message(6, kind: .messagePinned), message(7),
        ]
        let directMessages = [message(20, chatID: "dm", kind: .memberJoined)]
        let threadMessages = [rootMessages[0], message(21, kind: .memberRemoved, threadID: "1")]
        let allowed = GroupInfoResponse(
            id: "group", myRole: .member, kind: .group, speakingMode: .unrestricted,
            mySpeakingMode: .unrestricted, effectiveSpeakingMode: .unrestricted,
            membershipMessagePolicy: .init(visibility: .members, canView: true))
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(group: allowed)
        await api.setPolicyMessagePage(rootMessages, chatID: "group")
        await api.setPolicyMessagePage(directMessages, chatID: "dm")
        await api.setPolicyMessagePage(threadMessages, chatID: "group", threadID: "1")
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[],"showMembershipMessages":true}"#
                    .utf8))
        _ = try await store.groupInfo(chatID: "group")
        let root = ConversationTimelineModel(
            chatID: "group", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages)
        let direct = ConversationTimelineModel(
            chatID: "dm", currentUserID: 1, isGroupChat: false, source: store,
            messageStore: store.conversationMessages)
        let thread = ConversationTimelineModel(
            chatID: "group", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages, threadID: "1")
        for model in [root, direct, thread] {
            store.registerTimeline(model)
            await model.loadInitial()
        }
        XCTAssertEqual(root.rows.compactMap(\.messageID), rootMessages.map(\.id))

        _ = try await store.updateChatSettings(showMembershipMessages: false)
        XCTAssertEqual(
            root.rows.compactMap(\.messageID), [MessageID(1), MessageID(6), MessageID(7)])
        XCTAssertEqual(direct.rows.compactMap(\.messageID), directMessages.map(\.id))
        XCTAssertEqual(thread.rows.compactMap(\.messageID), threadMessages.map(\.id))
        XCTAssertEqual(store.currentUserProfile?.showMembershipMessages, false)

        let preferenceRestored = expectation(
            description: "Preference restores loaded announcements")
        let preferenceObservation = root.$rows.first {
            $0.compactMap(\.messageID) == rootMessages.map(\.id)
        }.sink { _ in preferenceRestored.fulfill() }
        defer { preferenceObservation.cancel() }
        _ = try await store.updateChatSettings(showMembershipMessages: true)
        await fulfillment(of: [preferenceRestored], timeout: 5)
        XCTAssertEqual(root.rows.compactMap(\.messageID), rootMessages.map(\.id))

        await api.setConversationPageMetadata(
            group: allowed.withMembershipMessagePolicy(.init(visibility: .nobody, canView: false)))
        _ = try await store.groupInfo(chatID: "group")
        XCTAssertEqual(
            root.rows.compactMap(\.messageID), [MessageID(1), MessageID(6), MessageID(7)])
        XCTAssertEqual(direct.rows.compactMap(\.messageID), directMessages.map(\.id))
        XCTAssertEqual(thread.rows.compactMap(\.messageID), threadMessages.map(\.id))

        let policyRestored = expectation(description: "Server policy restores loaded announcements")
        let policyObservation = root.$rows.first {
            $0.compactMap(\.messageID) == rootMessages.map(\.id)
        }.sink { _ in policyRestored.fulfill() }
        defer { policyObservation.cancel() }
        await api.setConversationPageMetadata(group: allowed)
        _ = try await store.groupInfo(chatID: "group")
        await fulfillment(of: [policyRestored], timeout: 5)
        XCTAssertEqual(root.rows.compactMap(\.messageID), rootMessages.map(\.id))
    }

    func testGroupChatWriteRestrictionIncludesAdminsAndCachedOfflinePermissions() async throws {
        let api = FakeChatAPI()
        let (store, queue, _, _) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        let profile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":0,"stickerPackOrder":[],"permissions":[],"groupChatWriteRestricted":false}"#
                    .utf8))
        store.currentUserProfile = profile
        let key = ConversationKey(chatID: "group")
        await api.setConversationPageMetadata(
            group: .init(id: key.chatID, myRole: .admin, kind: .group))
        try await store.prepareForwardDestination(key)
        XCTAssertEqual(store.currentSavedSendDecision(for: key), true)
        store.currentUserProfile = profile.withGroupChatWriteRestriction(true)
        XCTAssertEqual(store.currentSavedSendDecision(for: key), false)
        queue.setNetworkReachable(false)
        do {
            try await store.prepareForwardDestination(key)
            XCTFail("Cached offline permission must not bypass the account restriction")
        } catch SpeakingWriteError.groupChatWriteRestricted {}
        queue.setNetworkReachable(true)
        for threadID in [nil, "42"] {
            do {
                try await store.requireSpeakingPermission(chatID: key.chatID, threadID: threadID)
                XCTFail("Administrators must not bypass the account restriction")
            } catch SpeakingWriteError.groupChatWriteRestricted {}
        }
        let message = try TimelineTestFixtures.message(id: 1, chatID: key.chatID, at: 1)
        let deleted = await store.deleteMessage(message)
        XCTAssertFalse(deleted)
        do {
            _ = try await store.bulkRecallMessages([message])
            XCTFail("Bulk recall must obey the account restriction")
        } catch SpeakingWriteError.groupChatWriteRestricted {}
        XCTAssertTrue(store.groupChatWriteRestricted(chatID: key.chatID))
        store.retainChatForNavigation(
            .init(id: "dm", unreadCount: 0, archived: false, kind: .dm))
        XCTAssertFalse(store.groupChatWriteRestricted(chatID: "dm"))
        try await store.requireSpeakingPermission(chatID: "dm", threadID: nil)
    }

    func testGroupChatWriteRefusalFencesAnOlderProfileRefreshAndLaterRefreshCanLiftIt()
        async throws
    {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let profile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":0,"stickerPackOrder":[],"permissions":[],"groupChatWriteRestricted":false}"#
                    .utf8))
        store.currentUserProfile = profile
        await api.setAuthenticatedProfile(profile)
        let message = try TimelineTestFixtures.message(id: 1, chatID: "group", at: 1)
        await api.setDeleteMessageFailure(.http(status: 403, body: Data()))
        let ordinaryFailure = await store.deleteMessage(message)
        XCTAssertFalse(ordinaryFailure)
        XCTAssertEqual(store.currentUserProfile?.groupChatWriteRestricted, false)

        await api.holdNextMeRequest()
        let refresh = Task { await store.refreshGroupChatWriteRestriction() }
        await api.waitForMeRequest()
        await api.setDeleteMessageFailure(
            .http(status: 403, body: Data(#"{"reason":"groupChatWriteRestricted"}"#.utf8)))
        let refused = await store.deleteMessage(message)
        XCTAssertFalse(refused)
        XCTAssertEqual(store.currentUserProfile?.groupChatWriteRestricted, true)
        await api.releaseMeRequest(profile)
        await refresh.value
        XCTAssertEqual(store.currentUserProfile?.groupChatWriteRestricted, true)
        await store.refreshGroupChatWriteRestriction()
        XCTAssertEqual(store.currentUserProfile?.groupChatWriteRestricted, false)
    }

    func testMemberDirectoryReflectsRoleAndRemovalWithoutLosingItsCursor() async throws {
        let api = FakeChatAPI(removeMemberResults: [.success(())])
        await api.setConversationPageMetadata(
            group: .init(
                id: "group", myRole: .admin, kind: .group, speakingMode: .unrestricted,
                mySpeakingMode: .unrestricted, effectiveSpeakingMode: .unrestricted))
        await api.setMemberPage(
            .init(
                members: [
                    .init(uid: 2, username: "Peer", role: .member, speakingMode: .readOnly),
                    .init(uid: 3, role: .member, speakingMode: .unrestricted),
                ], nextCursor: 3, canManageMembers: true))
        let store = try inviteStore(api)
        defer { store.reset() }
        _ = try await store.groupInfo(chatID: "group")
        let directory = GroupMembersModel(chatID: "group", currentUserID: 1, store: store)
        await directory.loadIfNeeded()
        await store.applyRealtimeEvent(
            .memberSpeakingModeChanged(
                .init(
                    chatId: "group", uid: 2, role: .admin, speakingMode: .unrestricted,
                    groupSpeakingMode: .unrestricted, effectiveSpeakingMode: .unrestricted)),
            currentUserID: 1)
        XCTAssertEqual(
            directory.members.first,
            .init(
                uid: 2, username: "Peer", role: .admin, speakingMode: .unrestricted))
        try await store.removeGroupMember(chatID: "group", uid: 2, deleteMessages: nil)
        XCTAssertEqual(directory.members.map(\.uid), [3])
        XCTAssertEqual(directory.nextCursor, 3)
    }

    #if os(macOS)
        func testMemberProfileBackAndCloseWithHiddenToolbar() async throws {
            let api = FakeChatAPI()
            await api.setConversationPageMetadata(
                group: .init(
                    id: "source", myRole: .admin, kind: .group,
                    speakingMode: .unrestricted, mySpeakingMode: .unrestricted,
                    effectiveSpeakingMode: .unrestricted))
            let member = MemberResponse(uid: 7, role: .member, speakingMode: .threadsOnly)
            await api.setMemberPage(
                .init(members: [member], nextCursor: nil, canManageMembers: true))
            let store = try inviteStore(api)
            defer { store.reset() }
            _ = try await store.groupInfo(chatID: "source")
            var closes = 0
            let root = NavigationStack {
                ProfileMemberManagementLink(
                    store: store, chatID: "source", uid: 7, account: 1, onClose: { closes += 1 }
                )
                .toolbar(.hidden, for: .windowToolbar)
            }
            .transaction { $0.disablesAnimations = true }
            .accessibilityElement(children: .contain)
            .environment(\.accessibilityEnabled, true)
            let host = NSHostingController(rootView: root.frame(width: 380, height: 480))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 380, height: 480),
                styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            defer {
                window.contentViewController = nil
                window.close()
            }

            @MainActor func button(_ name: String, in element: AnyObject) -> AnyObject? {
                if element.accessibilityIdentifier?() == name
                    || element.accessibilityLabel?() == name,
                    element.responds(
                        to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
                {
                    return element
                }
                let children =
                    element.accessibilityChildren?() ?? (element as? NSView)?.subviews ?? []
                for child in children {
                    if let found = button(name, in: child as AnyObject) { return found }
                }
                return nil
            }
            @MainActor func press(_ name: String, line: UInt = #line) async throws {
                for _ in 0..<100 {
                    host.view.layoutSubtreeIfNeeded()
                    if let control = button(name, in: window) {
                        XCTAssertTrue(control.accessibilityPerformPress(), line: line)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTFail("Missing control: \(name)", line: line)
            }
            try await press("profile-manage-member")
            try await press(AppLanguage.localized("Back"))
            XCTAssertEqual(closes, 0)
            try await press("profile-manage-member")
            try await press(AppLanguage.localized("Close"))
            XCTAssertEqual(closes, 1)
        }
    #endif

    func testProfileMemberRequiresExactUIDAndRejectsLostAuthority() async throws {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(
            group: .init(
                id: "source", myRole: .admin, kind: .group, speakingMode: .repliesOnly,
                mySpeakingMode: .unrestricted, effectiveSpeakingMode: .unrestricted))
        let store = try inviteStore(api)
        defer { store.reset() }
        _ = try await store.groupInfo(chatID: "source")
        let next = MemberResponse(uid: 7, role: .member, speakingMode: .threadsOnly)
        await api.setMemberPage(.init(members: [next], nextCursor: nil, canManageMembers: true))
        let left = try await store.profileMember(chatID: "source", uid: 6)
        XCTAssertNil(left, "A later UID is not the target member")
        let current = try await store.profileMember(chatID: "source", uid: 7)
        XCTAssertEqual(current, next)
        let query = await api.lastMemberQuery
        XCTAssertEqual(query, ListMembersQuery(limit: 1, after: 6))
        XCTAssertEqual(
            store.memberSpeakingModesByChatID["source"]?[7]?.effectiveSpeakingMode, .repliesOnly)
        await api.setMemberPage(.init(members: [next], nextCursor: nil, canManageMembers: false))
        let denied = try await store.profileMember(chatID: "source", uid: 7)
        XCTAssertNil(denied)
        XCTAssertEqual(store.groupInfoByChatID["source"]?.myRole, .member)
        XCTAssertEqual(store.groupInfoByChatID["source"]?.effectiveSpeakingMode, .repliesOnly)
    }

    func testMemberRemovalDenialRevokesAdminAndFencesAnOlderGroupRead() async throws {
        let api = FakeChatAPI(removeMemberResults: [
            .failure(APIError.http(status: 403, body: Data()))
        ])
        let admin = GroupInfoResponse(
            id: "group", myRole: .admin, kind: .group,
            speakingMode: .readOnly, mySpeakingMode: .unrestricted,
            effectiveSpeakingMode: .unrestricted,
            membershipMessagePolicy: .init(visibility: .admins, canView: true))
        await api.setConversationPageMetadata(group: admin)
        let store = try inviteStore(api)
        defer { store.reset() }
        _ = try await store.groupInfo(chatID: "group")
        await api.suspendNextPolicyGroupInfo()
        let earlier = Task { try await store.groupInfo(chatID: "group") }
        await api.waitForPolicyGroupInfo()
        do {
            try await store.removeGroupMember(chatID: "group", uid: 2, deleteMessages: .last24Hours)
            XCTFail("The removal should be denied")
        } catch APIError.http(status: 403, body: _) {}
        await api.resumePolicyGroupInfo(with: admin)
        let result = try await earlier.value
        XCTAssertNil(result.myRole)
        XCTAssertNil(result.effectiveSpeakingMode)
        XCTAssertEqual(result.membershipMessagePolicy?.canView, false)
        do {
            try await store.removeGroupMember(chatID: "group", uid: 2, deleteMessages: .all)
            XCTFail("Management must stay unavailable until authority is confirmed")
        } catch GroupMembersActionError.notAuthorized {}
    }

    func testNotificationMenuRespectsPermanentMuteAndRestoresExplicitNotify() {
        let now = Date(timeIntervalSince1970: 100)
        let defaults = NotificationSettingsResponse(
            muteGroupChatsByDefault: false, muteDirectChatsByDefault: false)
        func chat(_ override: Bool?) -> ChatListItem {
            .init(
                id: "group", unreadCount: 0, mutedUntil: now.addingTimeInterval(30),
                muteOverride: override, archived: false, kind: .group)
        }
        XCTAssertEqual(
            ChatNotificationState(chat: chat(true), defaults: defaults, now: now), .muted)
        XCTAssertEqual(
            ChatNotificationState(chat: chat(nil), defaults: defaults, now: now), .temporary)
        XCTAssertEqual(
            ChatNotificationState(
                chat: chat(nil), defaults: defaults, now: now.addingTimeInterval(30)), .on)
        XCTAssertEqual(
            ChatNotificationState.unmute(chat(false), defaults: defaults, now: now).mode,
            .alwaysUnmuted)
        XCTAssertEqual(
            ChatNotificationState.unmute(chat(nil), defaults: defaults, now: now).mode, .inherit)
    }

    func testSpeakingEventsAndMutationsFenceLateGroupInfoResponses() async throws {
        let unrestricted = GroupInfoResponse(
            id: "group", myRole: .member, kind: .group, speakingMode: .unrestricted,
            mySpeakingMode: .unrestricted, effectiveSpeakingMode: .unrestricted)
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(group: unrestricted)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        _ = try await store.groupInfo(chatID: "group")

        await api.suspendNextPolicyGroupInfo()
        let beforeEvent = Task { try await store.groupInfo(chatID: "group") }
        await api.waitForPolicyGroupInfo()
        await store.applyRealtimeEvent(
            .groupSpeakingModeChanged(.init(chatId: "group", speakingMode: .readOnly)),
            currentUserID: 1)
        await api.resumePolicyGroupInfo(with: unrestricted)
        let eventResult = try await beforeEvent.value
        XCTAssertEqual(eventResult.effectiveSpeakingMode, .readOnly)
        do {
            try await store.requireSpeakingPermission(chatID: "group", threadID: nil)
            XCTFail("A late unrestricted fetch must not reopen the main composer")
        } catch {
            XCTAssertEqual((error as? SpeakingWriteError)?.speakingRestriction, .readOnly)
        }

        let readOnly = unrestricted.withSpeakingState(
            speakingMode: .readOnly, mySpeakingMode: .unrestricted,
            effectiveSpeakingMode: .readOnly, myRole: .member)
        await api.setConversationPageMetadata(group: readOnly)
        await api.setPolicySpeakingMutation(.init(chatId: "group", speakingMode: .threadsOnly))
        await api.suspendNextPolicyGroupInfo()
        let beforeMutation = Task { try await store.groupInfo(chatID: "group") }
        await api.waitForPolicyGroupInfo()
        _ = try await store.updateGroupSpeakingMode(chatID: "group", speakingMode: .threadsOnly)
        await api.resumePolicyGroupInfo(with: readOnly)
        let mutationResult = try await beforeMutation.value
        XCTAssertEqual(mutationResult.effectiveSpeakingMode, .threadsOnly)
        try await store.requireSpeakingPermission(chatID: "group", threadID: "42")
        do {
            try await store.requireSpeakingPermission(chatID: "group", threadID: nil)
            XCTFail("A late read-only fetch must not replace the committed threads-only policy")
        } catch {
            XCTAssertEqual((error as? SpeakingWriteError)?.speakingRestriction, .threadsOnly)
        }
    }

    func testChatMembershipChangedAddsGroupWithoutItsHiddenOwnJoinAnnouncement() async throws {
        let base = try TimelineTestFixtures.message(id: 1, chatID: "joined", at: 1)
        let announcement = MessageResponse(
            id: MessageID(2), chatId: "joined", clientGeneratedId: "own-join",
            messageType: .system, sender: base.sender,
            createdAt: base.createdAt.addingTimeInterval(1), message: "Joined",
            systemKind: .memberJoined)
        let joined = ChatListItem(
            id: "joined", name: "Joined group", lastMessageAt: base.createdAt, unreadCount: 0,
            lastMessage: base.replyPreview, archived: false, kind: .group,
            membershipMessagePolicy: .init(visibility: .nobody, canView: false))
        let api = FakeChatAPI(chatResults: [.success(.init(chats: []))])
        await api.setPolicyTargetedChat(joined)
        await api.setConversationPageMetadata(
            group: .init(
                id: "joined", myRole: .member, kind: .group,
                membershipMessagePolicy: .init(visibility: .nobody, canView: false)))
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[],"showMembershipMessages":false}"#
                    .utf8))
        await store.loadActiveChats()
        await store.applyRealtimeEvent(.message(announcement), currentUserID: 1)
        XCTAssertTrue(store.state.chats.isEmpty)
        let beforeMembership = await api.recordedChatQueries()
        XCTAssertEqual(
            beforeMembership.count, 1, "Own announcements must not drive list calibration")

        await store.applyRealtimeEvent(
            .chatMembershipChanged(.init(chatId: "joined")), currentUserID: 1)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.state.chats.first(where: { $0.id == "joined" }) == nil,
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        let visible = try XCTUnwrap(store.state.chats.first { $0.id == "joined" })
        XCTAssertEqual(visible.lastMessage?.id, base.id)
        XCTAssertEqual(store.state.chatListLoadPhase, .loaded)
        let requests = await api.recordedChatQueries()
        XCTAssertGreaterThan(requests.count, 1)
        XCTAssertTrue(requests.dropFirst().allSatisfy { $0.chatId == "joined" && $0.after == nil })
    }

    func testNotificationDefaultsDeferredDuringSaveAndReloadedAfterReconnect() async throws {
        let api = FakeChatAPI()
        await api.suspendNotificationPreferences()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let saving = Task { try await store.setNotificationDefault(kind: .group, muted: false) }
        await api.waitForNotificationPreferenceRequest(saving: true)
        try await store.loadNotificationDefaults()
        let initial = NotificationSettingsResponse(
            muteGroupChatsByDefault: false, muteDirectChatsByDefault: false)
        await api.resumeNotificationPreferenceRequest(saving: true, response: initial)
        try await saving.value
        await api.waitForNotificationPreferenceRequest(saving: false)

        let joined = expectation(description: "Reconnect requests a fresh snapshot")
        let reload = Task {
            joined.fulfill()
            try await store.loadNotificationDefaults()
        }
        await fulfillment(of: [joined], timeout: 1)
        await api.resumeNotificationPreferenceRequest(saving: false, response: initial)
        await api.waitForNotificationPreferenceRequest(saving: false)
        let latest = NotificationSettingsResponse(
            muteGroupChatsByDefault: false, muteDirectChatsByDefault: true)
        await api.resumeNotificationPreferenceRequest(saving: false, response: latest)
        try await reload.value
        XCTAssertEqual(store.state.notificationDefaults, latest)
    }

    func testNotificationNavigationRetainsExplicitlyClearedCachedPreferenceFields() async throws {
        let message = try TimelineTestFixtures.message(id: 2, chatID: "1", at: 2)
        let chat = ChatListItem(id: "1", unreadCount: 0, archived: false, kind: .group)
        let api = FakeChatAPI(chatResults: [.success(.init(chats: [chat]))])
        await api.setConversationPageMetadata(
            group: .init(
                id: "1", mutedUntil: .distantFuture, muteOverride: true,
                isMuted: true, kind: .group))
        await api.setNotificationMessage(message)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        let route = try XCTUnwrap(
            PushNotificationRoute(userInfo: [
                "wettyChat": ["type": "newMessage", "chatId": "1", "messageId": "2"]
            ]))
        let resolved = try await store.chatForNotification(route)
        XCTAssertNil(resolved.mutedUntil)
        XCTAssertNil(resolved.muteOverride)
        XCTAssertNil(resolved.isMuted)
    }

    func testNotificationWithMissingMessageStillAuthorizesConversation() async throws {
        for error in [
            APIError.http(status: 404, body: Data()),
            APIError.invalidResponse(statusCode: 404),
        ] {
            let api = FakeChatAPI()
            await api.setConversationPageMetadata(
                group: .init(id: "1", name: "Authorized chat", kind: .group))
            await api.setNotificationMessageError(error)
            let store = ChatStore(
                apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api),
                onInvalidToken: {})
            let route = try XCTUnwrap(
                PushNotificationRoute(userInfo: [
                    "wettyChat": ["type": "newMessage", "chatId": "1", "messageId": "404"]
                ]))
            let chat = try await store.chatForNotification(route)
            XCTAssertEqual(chat.id, "1")
            XCTAssertEqual(chat.name, "Authorized chat")
            store.reset()
        }
    }

    func testNotificationDoesNotTreatTransportFailureAsMissingMessage() async throws {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(group: .init(id: "1", kind: .group))
        await api.setNotificationMessageError(.unavailable)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let route = try XCTUnwrap(
            PushNotificationRoute(userInfo: [
                "wettyChat": ["type": "newMessage", "chatId": "1", "messageId": "404"]
            ]))
        do {
            _ = try await store.chatForNotification(route)
            XCTFail("Transport errors must remain retryable, not authorize a fallback")
        } catch {
            guard case APIError.unavailable = error else { return XCTFail("\(error)") }
        }
    }

    func testMissingNotificationMessageDoesNotBypassConversationAuthorization() async throws {
        let api = FakeChatAPI()
        await api.setNotificationMessageError(.invalidResponse(statusCode: 404))
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let route = try XCTUnwrap(
            PushNotificationRoute(userInfo: [
                "wettyChat": ["type": "newMessage", "chatId": "1", "messageId": "404"]
            ]))
        do {
            _ = try await store.chatForNotification(route)
            XCTFail("A missing message cannot authorize an inaccessible conversation")
        } catch {
            guard case APIError.unavailable = error else { return XCTFail("\(error)") }
        }
    }

    func testReceiptAcceptedDuringHeldListFencesItsOlderProjection() {
        let receipts = ConversationListReadReceipts()
        let key = ConversationKey(chatID: "1")
        receipts.acceptCached([(key, nil)])
        let receiptRequest = receipts.snapshot()
        let heldList = receipts.snapshot()
        XCTAssertTrue(receipts.accept(MessageID(9), for: key, version: receiptRequest))
        XCTAssertFalse(receipts.accept(MessageID(8), for: key, version: heldList))
        XCTAssertEqual(receipts.values[key], MessageID(9))
        receipts.acceptCached([(key, MessageID(1))])
        XCTAssertEqual(receipts.values[key], MessageID(9))
    }

    func testListReceiptsFenceOldSnapshotsAndClearAllDMTopicScopes() {
        let receipts = ConversationListReadReceipts()
        defer { receipts.reset() }
        let main = ConversationKey(chatID: "chat")
        let topic = ConversationKey(chatID: "chat", threadID: "10")
        let other = ConversationKey(chatID: "other")
        let version = receipts.snapshot()
        receipts.accept(MessageID(20), for: main, version: version)
        receipts.accept(MessageID(30), for: topic, version: version)
        receipts.accept(MessageID(40), for: other, version: version)
        let oldList = receipts.snapshot()

        receipts.refresh(chatID: "chat", clear: true) { _ in throw CancellationError() }
        XCTAssertNil(receipts.values[main])
        XCTAssertNil(receipts.values[topic])
        XCTAssertEqual(receipts.values[other], MessageID(40))
        XCTAssertFalse(receipts.accept(MessageID(20), for: main, version: oldList))
        XCTAssertFalse(receipts.accept(MessageID(30), for: topic, version: oldList))
        XCTAssertFalse(
            receipts.accept(
                MessageID(50), for: .init(chatID: "chat", threadID: "11"), version: oldList))
        XCTAssertNil(receipts.values[main])
        let authorized = receipts.snapshot()
        XCTAssertTrue(receipts.accept(MessageID(21), for: main, version: authorized))
        XCTAssertEqual(receipts.values[main], MessageID(21))
        XCTAssertNil(receipts.values[topic])
        receipts.acceptIfKnown(MessageID(99), for: main, version: oldList)
        XCTAssertEqual(receipts.values[main], MessageID(21))
    }

    func testListDeliveryUsesOnlyOwnConfirmedNonSystemPreviewAndAuthorizedDMScope() throws {
        let own = try TimelineTestFixtures.message(id: 20, at: 1).replyPreview
        func item(_ preview: MessagePreview, kind: ChatKind = .dm) -> ConversationListItem {
            .chat(
                ChatListItem(
                    id: "chat", lastMessageAt: preview.createdAt, unreadCount: 0,
                    lastMessage: preview, archived: false, kind: kind))
        }
        func status(_ item: ConversationListItem, draft: Bool = false, through: UInt64? = 20)
            -> MessageDeliveryStatusView.Status?
        {
            item.deliveryStatus(
                currentUserID: 1, hasDraft: draft, pending: nil,
                readThrough: through.map(MessageID.init))
        }
        XCTAssertEqual(status(item(own)), .read)
        XCTAssertEqual(status(item(own), through: 19), .sent)
        XCTAssertEqual(status(item(own), through: nil), .sent)
        XCTAssertEqual(status(item(own, kind: .group)), .sent)
        XCTAssertNil(status(item(own), draft: true))
        XCTAssertNil(status(item(own.redactedForDeletion())))
        XCTAssertNil(
            status(
                item(try TimelineTestFixtures.message(id: 21, at: 1, type: .system).replyPreview)))
        XCTAssertNil(
            status(item(try TimelineTestFixtures.message(id: 21, senderID: 2, at: 1).replyPreview)))
        let topic = ConversationListItem.thread(
            ThreadListItem(
                chatId: "chat", chatName: "DM topic", threadRootMessage: own,
                replyCount: 0, lastReplyAt: own.createdAt,
                unreadCount: 0, chatKind: .dm, subscribedAt: own.createdAt, archived: false))
        XCTAssertNil(status(topic))
    }

    func testListOutboxPreviewTracksQueueStateAndReordersWithoutAnOpenTimeline() async throws {
        let h = try await openDraftHarness()
        h.store.drafts.setDraftText("Newest outgoing", chatID: "chat")
        let submitted = await h.store.drafts.submitDraft(chatID: "chat")
        XCTAssertTrue(submitted)
        let key = ConversationKey(chatID: "chat")
        let pending = try XCTUnwrap(h.store.pendingListPreviews[key])
        let old = try TimelineTestFixtures.message(id: 1, at: 1).replyPreview
        let chat = ChatListItem(
            id: "chat", lastMessageAt: old.createdAt, unreadCount: 0,
            lastMessage: old, archived: false, kind: .dm)
        let item = ConversationListItem.chat(chat)
        XCTAssertEqual(
            item.deliveryStatus(
                currentUserID: 1, hasDraft: false, pending: pending, readThrough: MessageID(100)),
            .sending)
        let claim = try await h.localStore.claimNext(
            chatID: "chat", threadID: nil, expectedID: pending.clientGeneratedID, retryCreate: false
        )
        let sending = try XCTUnwrap(claim.message)
        XCTAssertEqual(
            item.deliveryStatus(
                currentUserID: 1, hasDraft: false, pending: sending, readThrough: MessageID(100)),
            .sending)
        let failed = try await h.localStore.fail(
            key: key, itemID: pending.clientGeneratedID,
            failure: .init(stage: .create, reason: .rejected, retry: .manual))
        XCTAssertNil(
            item.deliveryStatus(
                currentUserID: 1, hasDraft: false, pending: failed.outgoing.first,
                readThrough: MessageID(100)))
        let newer = ChatListItem(
            id: "other", lastMessageAt: old.createdAt.addingTimeInterval(1), unreadCount: 0,
            archived: false, kind: .dm)
        let ordered = ConversationListItem.entries(
            chats: [newer, chat],
            threads: [], scope: .messages, pendingPreviews: h.store.pendingListPreviews)
        XCTAssertEqual(ordered.first?.id, key)
        XCTAssertNil(
            item.deliveryStatus(
                currentUserID: 1, hasDraft: true, pending: pending, readThrough: MessageID(100)))
    }

    func testSidebarSelectionClearsNestedForwardedRoutesAndRejectsStalePushes() {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let first = ConversationKey(chatID: "first")
        let second = ConversationKey(chatID: "second")
        let session = ForwardedRecordsSession(
            store: store, root: .chat(chatID: first.chatID, messageID: MessageID(10)))
        let root: ConversationDetailNavigation.Route = .destination(
            .records(.init(session: session)))
        let child: ConversationDetailNavigation.Route = .destination(
            .records(.init(session: session, bundleID: "child")))
        var navigation = ConversationDetailNavigation(conversation: first, path: [root, child])

        XCTAssertTrue(navigation.canPush(from: child, in: first))
        XCTAssertFalse(navigation.canPush(from: root, in: first))
        navigation.path.removeLast()
        XCTAssertTrue(navigation.canPush(from: root, in: first))
        navigation.path.append(child)

        XCTAssertFalse(
            navigation.select(second), "A different chat does not preserve the old anchor")
        XCTAssertEqual(navigation.conversation, second)
        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertFalse(navigation.canPush(from: child, in: first))
        XCTAssertFalse(navigation.canPush(from: nil, in: first))
        XCTAssertTrue(navigation.canPush(from: nil, in: second))

        navigation = ConversationDetailNavigation(conversation: first, path: [root, child])
        XCTAssertTrue(
            navigation.select(first), "Reselecting the chat restores its existing timeline")
        XCTAssertEqual(navigation.conversation, first)
        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertFalse(navigation.canPush(from: child, in: first))
    }

    #if os(iOS)
        func testForwardedMessagesPushAndPopWithoutReloadingSourceConversation() async throws {
            let source = try TimelineTestFixtures.message(id: 1, at: 1)
            let card = MessageResponse(
                id: MessageID(10), chatId: "chat", clientGeneratedId: "forward-card",
                messageType: .forwarded, sender: source.sender, createdAt: source.createdAt,
                forwardedBundleId: "root",
                forwardedPreview: .init(total: 2, containsForwardedMessages: true, messages: []))
            let nested = ForwardedMessageResponse(
                originalMessageId: MessageID(2), originalChatId: "source", message: nil,
                messageType: .forwarded, sender: source.sender,
                originalCreatedAt: source.createdAt, forwardedBundleId: "child")
            let leaf = ForwardedMessageResponse(
                originalMessageId: source.id, originalChatId: "source", message: source.message,
                messageType: .text, sender: source.sender, originalCreatedAt: source.createdAt)
            let api = FakeChatAPI(
                messageResults: ["chat": [.success(.init(messages: [card]))]])
            await api.setStickerLibrary(owned: [])
            await api.setForwardedResponses([
                .init(total: 2, messages: [leaf, nested]), .init(total: 1, messages: [leaf]),
            ])
            await api.setConversationPageMetadata(
                group: .init(id: "chat", myRole: .admin, kind: .group))
            let store = ChatStore(
                apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api),
                onInvalidToken: {})
            store.currentUserProfile = try JSONDecoder().decode(
                MeResponse.self,
                from: Data(
                    #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                        .utf8))
            var path: [String] = []
            let root = NavigationStack(path: Binding(get: { path }, set: { path = $0 })) {
                ChatDetailView(chat: chat(id: "chat"), currentUserID: 1, store: store)
                    .modifier(ChatHeaderOverlay { Text("Conversation") })
                    .toolbar(.hidden, for: .navigationBar)
            }
            let window = UIWindow(
                windowScene: try XCTUnwrap(
                    UIApplication.shared.connectedScenes.first as? UIWindowScene))
            window.rootViewController = UIHostingController(
                rootView: root.environment(\.scenePhase, .active))
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                store.reset()
            }

            func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
                (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
            }
            func controllers<T: UIViewController>(_ type: T.Type, in controller: UIViewController)
                -> [T]
            {
                (controller as? T).map { [$0] }
                    ?? controller.children.flatMap { controllers(type, in: $0) }
            }
            func waitUntil(line: UInt = #line, _ ready: () -> Bool) async throws {
                for _ in 0..<100 {
                    if ready() { return }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let failure = XCTAttachment(
                    image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                    })
                failure.name = "Navigation timeout at line \(line)"
                failure.lifetime = .keepAlways
                add(failure)
                _ = try XCTUnwrap(
                    ready() ? true : nil, "Navigation did not reach the expected visible state",
                    line: line)
            }
            try await waitUntil {
                !views(TimelineForwardedCardView.self, in: window).isEmpty
            }
            // Background saved-status failure must not steal the navigation surface.
            await store.savedMessages.ensure(chatID: "chat")
            XCTAssertNotNil(store.savedMessages.scopeError(chatID: "chat"))
            XCTAssertNil(store.savedMessages.errorMessage)
            let navigation = try XCTUnwrap(
                controllers(
                    UINavigationController.self, in: try XCTUnwrap(window.rootViewController)
                ).first)
            let conversationController = try XCTUnwrap(
                controllers(
                    TimelineCollectionViewController.self,
                    in: try XCTUnwrap(navigation.topViewController)
                ).first)
            let conversationCollection = try XCTUnwrap(
                views(UICollectionView.self, in: conversationController.view).first)
            // The floating header can update the top inset after the first card appears.
            // Sample both ends independently, without waiting for a particular offset.
            func settledPosition() async throws -> CGPoint {
                var previous: (CGRect, UIEdgeInsets)?
                var stableSamples = 0
                try await waitUntil {
                    window.layoutIfNeeded()
                    let sample = (
                        conversationCollection.bounds, conversationCollection.adjustedContentInset
                    )
                    defer { previous = sample }
                    guard navigation.transitionCoordinator == nil,
                        window.rootViewController?.presentedViewController == nil,
                        conversationCollection.window === window,
                        let previous, previous == sample
                    else {
                        stableSamples = 0
                        return false
                    }
                    stableSamples += 1
                    return stableSamples >= 10
                }
                return conversationCollection.contentOffset
            }
            let position = try await settledPosition()
            try XCTUnwrap(views(TimelineForwardedCardView.self, in: window).first)
                .sendActions(for: .touchUpInside)
            try await waitUntil {
                navigation.viewControllers.count == 2
                    && navigation.transitionCoordinator == nil
                    && navigation.topViewController.map {
                        !views(TimelineForwardedCardView.self, in: $0.view).isEmpty
                    } == true
            }
            XCTAssertNil(window.rootViewController?.presentedViewController)
            XCTAssertFalse(navigation.isNavigationBarHidden)
            let parentPage = try XCTUnwrap(navigation.topViewController)
            try XCTUnwrap(views(TimelineForwardedCardView.self, in: parentPage.view).first)
                .sendActions(for: .touchUpInside)
            try await waitUntil {
                navigation.viewControllers.count == 3 && navigation.transitionCoordinator == nil
            }
            let attachment = XCTAttachment(
                image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                })
            attachment.name = "Pushed nested forwarded messages"
            attachment.lifetime = .keepAlways
            add(attachment)
            navigation.popViewController(animated: false)
            try await waitUntil { navigation.topViewController === parentPage }
            navigation.popViewController(animated: false)
            try await waitUntil { navigation.viewControllers.count == 1 }
            let returnedPosition = try await settledPosition()
            XCTAssertTrue(
                controllers(
                    TimelineCollectionViewController.self,
                    in: try XCTUnwrap(navigation.topViewController)
                ).first === conversationController)
            XCTAssertEqual(returnedPosition.y, position.y, accuracy: 1)
            let requests = await api.recordedMessageChatIDs()
            XCTAssertEqual(
                requests, ["chat"], "Back must not reload or reposition the source timeline")
            let detailRequests = await api.recordedForwardedRequests()
            XCTAssertEqual(
                detailRequests,
                [
                    .chat(chatID: "chat", messageID: card.id, bundleID: nil),
                    .chat(chatID: "chat", messageID: card.id, bundleID: "child"),
                ])
        }
    #endif

    func testForwardedRecordsUseFullCapturedTimelineAndBundleLocalReplies() async throws {
        let original = try TimelineTestFixtures.message(
            id: 1, chatID: "source", at: 1, text: "Captured original")
        let preview = ForwardedMessagePreviewResponse(
            originalMessageId: original.id, originalChatId: original.chatId,
            message: original.message, messageType: original.messageType,
            sender: original.sender, originalCreatedAt: original.createdAt)
        let captured: [ForwardedMessageResponse] = (1...55).map { index in
            let reply: ForwardedReplyResponse?
            if index == 2 {
                reply = .internal(originalMessageId: original.id, preview: preview)
            } else if index == 3 {
                reply = .redacted
            } else {
                reply = nil
            }
            return ForwardedMessageResponse(
                originalMessageId: MessageID(UInt64(index)), originalChatId: original.chatId,
                message: index == 1
                    ? original.message : index == 4 ? "pendingAudio" : "Captured \(index)",
                messageType: index == 4 ? .placeholder : index == 5 ? .forwarded : .text,
                sender: original.sender,
                originalCreatedAt: original.createdAt.addingTimeInterval(Double(index)),
                reply: reply, forwardedBundleId: index == 5 ? "child" : nil)
        }
        let response = ForwardedMessagesResponse(total: captured.count, messages: captured)
        let child = ForwardedMessagesResponse(total: 1, messages: [captured[0]])
        let api = FakeChatAPI()
        await api.setForwardedResponses([response, child])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let session = ForwardedRecordsSession(
            store: store, root: .chat(chatID: "destination", messageID: MessageID(900)))
        session.load(.root)
        let snapshot = try await waitForForwardedSnapshot(session)
        let rows = snapshot.timeline.rows.compactMap { row -> TimelineMessageRow? in
            if case .message(let message) = row { return message }
            return nil
        }
        XCTAssertEqual(rows.count, 55, "The fixed snapshot must not truncate at live page size")
        XCTAssertEqual(rows.map(\.entry.serverID), captured.map { Optional($0.originalMessageId) })
        XCTAssertTrue(rows.allSatisfy(\.isOutgoing))
        XCTAssertEqual(rows[1].entry.remoteMessage?.replyToMessage?.id, original.id)
        XCTAssertEqual(rows[1].entry.remoteMessage?.replyToMessage?.message, original.message)
        XCTAssertTrue(rows[2].capturedReplyRedacted)
        XCTAssertNil(rows[2].entry.remoteMessage?.replyToMessage)
        XCTAssertEqual(rows[3].entry.remoteMessage?.messageType, .placeholder)
        XCTAssertEqual(rows[3].entry.remoteMessage?.message, "pendingAudio")
        XCTAssertTrue(rows[3].entry.remoteMessage?.attachments.isEmpty == true)
        XCTAssertEqual(snapshot.childBundleIDs, ["child"])
        let internalJump = await snapshot.timeline.jumpToMessage(original.id)
        XCTAssertEqual(internalJump, .reached)
        let absentJump = await snapshot.timeline.jumpToMessage(MessageID(999))
        XCTAssertEqual(absentJump, .missing)

        session.load(.bundle("child"))
        _ = try await waitForForwardedSnapshot(session, key: .bundle("child"))
        session.load(.root)
        let preserved = try await waitForForwardedSnapshot(session)
        XCTAssertTrue(
            preserved === snapshot, "Returning from a child preserves the parent timeline")
        let requests = await api.recordedForwardedRequests()
        XCTAssertEqual(
            requests,
            [
                .chat(chatID: "destination", messageID: MessageID(900), bundleID: nil),
                .chat(chatID: "destination", messageID: MessageID(900), bundleID: "child"),
            ])
        let originalChatRequests = await api.recordedMessageChatIDs()
        XCTAssertTrue(originalChatRequests.isEmpty, "Captured replies must never hydrate originals")
        XCTAssertTrue(store.conversationStateScope.isEmpty, "Record timelines do not subscribe")
    }

    func testForwardedRecordRootDeletionAndAccessLossFenceDelayedChildResponses() async throws {
        for losesMembership in [false, true] {
            let original = try TimelineTestFixtures.message(id: 1, at: 1)
            let card = ForwardedMessageResponse(
                originalMessageId: original.id, originalChatId: original.chatId,
                message: nil, messageType: .forwarded, sender: original.sender,
                originalCreatedAt: original.createdAt, forwardedBundleId: "child")
            let response = ForwardedMessagesResponse(total: 1, messages: [card])
            let api = FakeChatAPI(removeMemberResults: [.success(())])
            await api.setForwardedResponses([response])
            let store = ChatStore(
                apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {}
            )
            defer { store.reset() }
            store.currentUserProfile = try JSONDecoder().decode(
                MeResponse.self,
                from: Data(
                    #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                        .utf8))
            let session = ForwardedRecordsSession(
                store: store, root: .chat(chatID: "chat", messageID: MessageID(900)))
            session.load(.root)
            let snapshot = try await waitForForwardedSnapshot(session)
            XCTAssertFalse(snapshot.timeline.rows.isEmpty)
            await api.suspendNextForwardedRequest()
            session.load(.bundle("child"))
            await api.waitForForwardedRequest()

            if losesMembership {
                try await store.leaveGroup(chatID: "chat", uid: 1)
            } else {
                let deletedRoot = try TimelineTestFixtures.message(
                    id: 900, at: 2, type: .forwarded, isDeleted: true)
                store.conversationMessages.apply(.messageDeleted(deletedRoot))
            }
            guard case .unavailable = session.phase(for: .root) else {
                return XCTFail("Root authority loss must immediately make all records unavailable")
            }
            XCTAssertTrue(
                snapshot.timeline.rows.isEmpty, "Already captured content must be cleared")
            await api.resumeForwardedRequest(with: response)
            try await Task.sleep(for: .milliseconds(30))
            session.load(.root, retry: true)
            guard case .unavailable = session.phase(for: .bundle("child")) else {
                return XCTFail(
                    "A late authorized-before-revocation result must not restore content")
            }
            XCTAssertTrue(session.records.isEmpty)
            let requests = await api.recordedForwardedRequests()
            XCTAssertEqual(requests.count, 2, "Unavailable roots cannot retry with stale authority")
        }
    }

    func testSavedForwardedRecordsSurviveSourceDeletionAndChatDeparture() async throws {
        let original = try TimelineTestFixtures.message(id: 1, at: 1)
        let captured = ForwardedMessageResponse(
            originalMessageId: original.id, originalChatId: original.chatId,
            message: original.message, messageType: original.messageType,
            sender: original.sender, originalCreatedAt: original.createdAt)
        let response = ForwardedMessagesResponse(total: 1, messages: [captured])
        let card = ForwardedMessageResponse(
            originalMessageId: MessageID(2), originalChatId: original.chatId,
            message: nil, messageType: .forwarded, sender: original.sender,
            originalCreatedAt: original.createdAt, forwardedBundleId: "saved-child")
        let rootResponse = ForwardedMessagesResponse(total: 2, messages: [captured, card])
        let api = FakeChatAPI(removeMemberResults: [.success(())])
        await api.setForwardedResponses([rootResponse])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let session = ForwardedRecordsSession(store: store, root: .saved(messageID: "saved-root"))
        session.load(.root)
        let snapshot = try await waitForForwardedSnapshot(session)
        await api.suspendNextForwardedRequest()
        session.load(.bundle("saved-child"))
        await api.waitForForwardedRequest()
        store.conversationMessages.apply(.messageDeleted(original.redactedForDeletion()))
        let deletedWrapper = try TimelineTestFixtures.message(
            id: 900, at: 2, type: .forwarded, isDeleted: true)
        store.conversationMessages.apply(.messageDeleted(deletedWrapper))
        try await store.leaveGroup(chatID: "chat", uid: 1)
        let preserved = try await waitForForwardedSnapshot(session)
        XCTAssertTrue(preserved === snapshot, "Saved ownership is independent of live chat access")
        XCTAssertEqual(snapshot.timeline.rows.compactMap(\.messageID), [original.id, MessageID(2)])
        await api.resumeForwardedRequest(with: response)
        let child = try await waitForForwardedSnapshot(session, key: .bundle("saved-child"))
        XCTAssertEqual(child.timeline.rows.compactMap(\.messageID), [original.id])
        let requests = await api.recordedForwardedRequests()
        XCTAssertEqual(
            requests,
            [
                .saved(savedMessageID: "saved-root", bundleID: nil),
                .saved(savedMessageID: "saved-root", bundleID: "saved-child"),
            ])
        let originalChatRequests = await api.recordedMessageChatIDs()
        XCTAssertTrue(originalChatRequests.isEmpty)
    }

    private func waitForForwardedSnapshot(
        _ session: ForwardedRecordsSession,
        key: ForwardedRecordsSession.Key = .root,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> ForwardedRecordSnapshot {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            switch session.phase(for: key) {
            case .ready(let snapshot): return snapshot
            case .failed, .unavailable:
                XCTFail("Expected captured records to load", file: file, line: line)
                throw FakeChatAPIError.failed
            case .loading:
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        XCTFail("Timed out loading captured records", file: file, line: line)
        throw FakeChatAPIError.failed
    }

    func testMessageAndReactionReadCursorsRemainIndependentAndBackgroundCannotAcknowledge()
        async throws
    {
        let chat = ChatListItem(
            id: "chat", unreadCount: 8, unreadMentions: 2, unreadReactions: 4,
            lastReadMessageId: MessageID(1), archived: false, kind: .group)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [chat]))],
            readResults: [
                .success(
                    .init(
                        lastReadMessageId: MessageID(9), unreadCount: 0,
                        unreadMentions: 0, unreadReactions: 4))
            ],
            reactionAckResults: [.success(.init(unreadReactions: 1))])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.cancelRealtimeRecovery() }
        await store.loadActiveChats()
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        XCTAssertEqual(store.state.chats.first?.unreadCount, 0)
        XCTAssertEqual(store.state.chats.first?.unreadMentions, 0)
        XCTAssertEqual(store.state.chats.first?.unreadReactions, 4)

        _ = try await store.acknowledgeReactions(
            chatID: "chat", threadID: nil, readThrough: "2026-09-01T12:00:00Z")
        XCTAssertEqual(store.state.chats.first?.unreadReactions, 1)
        XCTAssertEqual(store.state.chats.first?.lastReadMessageId, MessageID(9))
        XCTAssertEqual(store.state.chats.first?.unreadCount, 0)
        XCTAssertEqual(store.state.chats.first?.unreadMentions, 0)

        store.setForegroundActive(false)
        do {
            _ = try await store.acknowledgeReactions(
                chatID: "chat", threadID: nil, readThrough: nil)
            XCTFail("Background navigation must not consume newer reactions")
        } catch is CancellationError {
        }
        let requests = await api.recordedReactionAckRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(store.state.chats.first?.unreadReactions, 1)
    }

    func testArchiveKeepsParentIndependentAndFencesStaleRefresh() async throws {
        let parent = ChatListItem(
            id: "chat", name: "Group", unreadCount: 7, archived: false, kind: .group)
        let thread = try ScopeTestFixtures.thread(chatID: "chat", id: 1)
        let api = FakeChatAPI(
            threadResults: [.success(.init(threads: [thread]))],
            archiveResults: [
                .success(()), .success(()), .failure(APIError.unavailable), .success(()),
                .success(()),
            ],
            suspendChatRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.cancelRealtimeRecovery() }
        let initial = Task { await store.loadActiveChats() }
        await api.waitForChatRequest()
        await api.resumeChatRequest(with: .success(.init(chats: [parent])))
        await initial.value
        await store.loadActiveThreads()

        await store.performListAction(
            .archive, conversation: .init(chatID: "chat", threadID: "1"))
        XCTAssertTrue(store.state.threads.isEmpty)
        XCTAssertEqual(store.state.archivedThreads.first?.threadRootMessage.id, MessageID(1))
        XCTAssertEqual(store.state.archivedThreads.first?.archived, true)
        XCTAssertEqual(store.state.chats, [parent])

        let refresh = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        await store.performListAction(.archive, conversation: .init(chatID: "chat"))
        XCTAssertTrue(store.state.chats.isEmpty)
        await api.resumeChatRequest(with: .success(.init(chats: [parent])))
        await api.waitForChatRequest()
        XCTAssertTrue(store.state.chats.isEmpty)
        await api.resumeChatRequest(with: .success(.init(chats: [])))
        await refresh.value
        XCTAssertTrue(store.state.chats.isEmpty)
        XCTAssertEqual(store.state.archivedChats.first?.id, "chat")
        XCTAssertEqual(store.state.archivedChats.first?.archived, true)
        XCTAssertEqual(store.state.archivedChats.first?.mutedUntil, parent.mutedUntil)
        await store.performListAction(.unarchive, conversation: .init(chatID: "chat"))
        XCTAssertTrue(store.state.chats.isEmpty)
        XCTAssertEqual(store.state.archivedChats.first?.id, "chat")
        XCTAssertNotNil(store.listActionError)

        await store.performListAction(.unarchive, conversation: .init(chatID: "chat"))
        XCTAssertEqual(store.state.chats, [parent])
        XCTAssertTrue(store.state.archivedChats.isEmpty)
        XCTAssertEqual(store.state.archivedThreads.first?.threadRootMessage.id, MessageID(1))
        await store.performListAction(
            .unarchive, conversation: .init(chatID: "chat", threadID: "1"))
        XCTAssertEqual(store.state.threads, [thread])
        XCTAssertTrue(store.state.archivedThreads.isEmpty)
        XCTAssertEqual(store.state.chats, [parent])
        XCTAssertNil(store.listActionError)
    }

    func testLeaveRemovesConversationAndFencesLateListSnapshotWithoutDiscardingDrafts() async throws
    {
        let target = ChatListItem(
            id: "chat", name: "Group", unreadCount: 7, archived: false, kind: .group)
        let other = ChatListItem(
            id: "other", name: "Other", unreadCount: 2, archived: false, kind: .group)
        let archivedTarget = ChatListItem(
            id: "chat", name: "Group", unreadCount: 3, archived: true, kind: .group)
        let activeThread = try ScopeTestFixtures.thread(chatID: "chat", id: 1)
        let archivedThread = try ScopeTestFixtures.thread(
            chatID: "chat", id: 2, archived: true)
        let api = FakeChatAPI(
            threadResults: [.success(.init(threads: [activeThread]))],
            archivedChatResults: [.success(.init(chats: [archivedTarget]))],
            archivedThreadResults: [.success(.init(threads: [archivedThread]))],
            removeMemberResults: [.success(())],
            suspendChatRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.cancelRealtimeRecovery() }

        let initial = Task { await store.loadActiveChats() }
        await api.waitForChatRequest()
        await api.resumeChatRequest(with: .success(.init(chats: [target, other])))
        await initial.value
        await store.loadActiveThreads()
        await store.loadArchivedChats()
        await store.loadArchivedThreads()
        store.drafts.setDraftText("Unsaved draft", chatID: "chat")

        let refresh = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        let leave = Task { try await store.leaveGroup(chatID: "chat", uid: 1) }
        try await leave.value

        XCTAssertEqual(store.state.chats, [other])
        XCTAssertTrue(store.state.archivedChats.isEmpty)
        XCTAssertTrue(store.state.threads.isEmpty)
        XCTAssertTrue(store.state.archivedThreads.isEmpty)
        XCTAssertEqual(store.drafts.draftText(chatID: "chat"), "Unsaved draft")

        await api.resumeChatRequest(with: .success(.init(chats: [target, other])))
        await api.waitForChatRequest()
        XCTAssertEqual(store.state.chats, [other])
        await api.resumeChatRequest(with: .success(.init(chats: [other])))
        await refresh.value
        XCTAssertEqual(store.state.chats, [other])
        XCTAssertTrue(store.state.archivedChats.isEmpty)
        XCTAssertTrue(store.state.threads.isEmpty)
        XCTAssertTrue(store.state.archivedThreads.isEmpty)
    }

    func testNotificationSettingPreservesPreviewReadStateAndArchive() async throws {
        let message = try TimelineTestFixtures.message(id: 2, at: 2)
        let chat = ChatListItem(
            id: "chat", name: "Group", lastMessageAt: Date(timeIntervalSince1970: 2),
            unreadCount: 7, lastReadMessageId: MessageID(1), lastMessage: message.replyPreview,
            archived: true, kind: .group)
        let mutedUntil = Date(timeIntervalSince1970: 3_600)
        let api = FakeChatAPI(
            archivedChatResults: [.success(.init(chats: [chat]))],
            notificationResults: [
                .success(
                    .init(
                        chatId: "chat", kind: .group, archived: true,
                        mutedUntil: mutedUntil, isMuted: true)),
                .success(
                    .init(
                        chatId: "chat", kind: .group, archived: true,
                        muteOverride: false, isMuted: false)),
            ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.cancelRealtimeRecovery() }
        await store.loadArchivedChats()

        let response = try await store.setNotificationSetting(
            chatID: "chat", request: .init(mode: .temporarilyMuted, durationSeconds: 3_600))
        XCTAssertEqual(response.mutedUntil, mutedUntil)
        let muted = try XCTUnwrap(store.state.archivedChats.first)
        XCTAssertEqual(muted.unreadCount, chat.unreadCount)
        XCTAssertEqual(muted.lastReadMessageId, chat.lastReadMessageId)
        XCTAssertEqual(muted.lastMessage, chat.lastMessage)
        XCTAssertEqual(muted.mutedUntil, mutedUntil)
        XCTAssertTrue(muted.archived)

        try await store.setNotificationSetting(chatID: "chat", request: .init(mode: .alwaysUnmuted))
        let unmuted = try XCTUnwrap(store.state.archivedChats.first)
        XCTAssertEqual(unmuted.unreadCount, chat.unreadCount)
        XCTAssertEqual(unmuted.lastReadMessageId, chat.lastReadMessageId)
        XCTAssertEqual(unmuted.lastMessage, chat.lastMessage)
        XCTAssertNil(unmuted.mutedUntil)
        XCTAssertEqual(unmuted.muteOverride, false)
        XCTAssertTrue(unmuted.archived)
        XCTAssertTrue(store.state.chats.isEmpty)
    }

    func testMarkUnreadRewindsOnlyItsArchivedChatAndPreservesStateOnFailure() async throws {
        let message = try TimelineTestFixtures.message(id: 2, at: 2)
        let chat = ChatListItem(
            id: "chat", unreadCount: 0, lastReadMessageId: message.id,
            lastMessage: message.replyPreview, archived: true, kind: .group)
        let other = ChatListItem(id: "other", unreadCount: 4, archived: false, kind: .group)
        let thread = try ScopeTestFixtures.thread(chatID: "chat", id: 1)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [other]))],
            threadResults: [.success(.init(threads: [thread]))],
            archivedChatResults: [.success(.init(chats: [chat]))],
            readResults: [.success(.init(lastReadMessageId: message.id, unreadCount: 0))],
            unreadResults: [
                .failure(APIError.unavailable),
                .success(.init(lastReadMessageId: nil, unreadCount: 1)),
            ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.cancelRealtimeRecovery() }
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages)
        store.registerTimeline(model)
        var readNotifications: [MessageID] = []
        store.onNotificationRead = { _, id in readNotifications.append(id) }
        await store.loadActiveChats()
        await store.loadActiveThreads()
        await store.loadArchivedChats()
        await store.performListAction(.markUnread, conversation: .init(chatID: "chat"))
        XCTAssertEqual(store.state.archivedChats, [chat])
        XCTAssertEqual(store.state.chats, [other])
        XCTAssertEqual(model.jumpUnreadCount, 0)
        XCTAssertNotNil(store.listActionError)

        await store.performListAction(.markUnread, conversation: .init(chatID: "chat"))
        XCTAssertNil(store.state.archivedChats.first?.lastReadMessageId)
        XCTAssertEqual(store.state.archivedChats.first?.unreadCount, 1)
        XCTAssertEqual(model.jumpUnreadCount, 1)
        XCTAssertEqual(store.state.chats.last, other)
        XCTAssertEqual(store.state.threads, [thread])
        XCTAssertTrue(readNotifications.isEmpty)
        XCTAssertNil(store.listActionError)

        await store.performListAction(.markRead, conversation: .init(chatID: "chat"))
        XCTAssertEqual(store.state.archivedChats.first?.unreadCount, 0)
        XCTAssertEqual(model.jumpUnreadCount, 0)
        XCTAssertEqual(readNotifications, [message.id])
    }

    func testReadResponseUpdatesOnlyItsArchivedConversationBadge() async throws {
        let parent = ChatListItem(
            id: "chat", name: "Group", unreadCount: 7, archived: true, kind: .group)
        let thread = try ScopeTestFixtures.thread(chatID: "chat", id: 1, archived: true)
        let api = FakeChatAPI(
            archivedChatResults: [.success(.init(chats: [parent]))],
            archivedThreadResults: [.success(.init(threads: [thread]))],
            readResults: [
                .success(.init(lastReadMessageId: MessageID(2), unreadCount: 0)),
                .success(.init(lastReadMessageId: MessageID(3), unreadCount: 2)),
                .success(.init(lastReadMessageId: MessageID(4), unreadCount: 3)),
            ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let parentModel = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages)
        let threadModel = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages, threadID: "1")
        let unlistedModel = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages, threadID: "unlisted")
        for model in [parentModel, threadModel, unlistedModel] { store.registerTimeline(model) }
        await store.loadArchivedChats()
        await store.loadArchivedThreads()
        XCTAssertEqual(store.chat(id: thread.chatId), parent)
        XCTAssertEqual(parentModel.jumpUnreadCount, 7)
        XCTAssertEqual(threadModel.jumpUnreadCount, thread.unreadCount)
        try await store.markRead(chatID: "chat", threadID: "1", messageID: MessageID(2))
        XCTAssertEqual(store.state.archivedThreads.first?.lastReadMessageId, MessageID(2))
        XCTAssertEqual(store.state.archivedThreads.first?.unreadCount, 0)
        XCTAssertEqual(store.state.archivedChats.first, parent)
        XCTAssertEqual(parentModel.jumpUnreadCount, 7)
        XCTAssertEqual(threadModel.jumpUnreadCount, 0)
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(3))
        XCTAssertEqual(store.state.archivedChats.first?.lastReadMessageId, MessageID(3))
        XCTAssertEqual(store.state.archivedChats.first?.unreadCount, 2)
        XCTAssertEqual(store.state.archivedThreads.first?.lastReadMessageId, MessageID(2))
        XCTAssertEqual(parentModel.jumpUnreadCount, 2)
        try await store.markRead(chatID: "chat", threadID: "unlisted", messageID: MessageID(4))
        XCTAssertEqual(unlistedModel.jumpUnreadCount, 3)
        XCTAssertEqual(threadModel.jumpUnreadCount, 0)
        XCTAssertEqual(parentModel.jumpUnreadCount, 2)
    }

    func testReadReceiptMergesPreAcknowledgementListWithoutRefetchingOtherRows() async throws {
        let api = FakeChatAPI(
            readResults: [.success(.init(lastReadMessageId: MessageID(1), unreadCount: 0))],
            suspendChatRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let refresh = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(1))
        await api.resumeChatRequest(
            with: .success(
                .init(chats: [
                    ChatListItem(
                        id: "chat", name: "Fresh preview metadata", unreadCount: 9,
                        archived: false, kind: .group),
                    ChatListItem(id: "other", unreadCount: 3, archived: false, kind: .group),
                ])))
        await refresh.value
        XCTAssertEqual(store.state.chats.first?.unreadCount, 0)
        XCTAssertEqual(store.state.chats.first?.lastReadMessageId, MessageID(1))
        XCTAssertEqual(store.state.chats.first?.name, "Fresh preview metadata")
        XCTAssertEqual(store.state.chats.last?.unreadCount, 3)
        let requests = await api.recordedChatQueries()
        XCTAssertEqual(requests.count, 1, "Read progress must not refetch an entire list")
    }

    func testLoadActiveChatsPreservesServerOrder() async {
        let api = FakeChatAPI(chatResults: [
            .success(ListChatsResponse(chats: [chat(id: "2"), chat(id: "1")]))
        ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})

        await store.loadActiveChats()

        XCTAssertEqual(store.state.chatListLoadPhase, .loaded)
        XCTAssertEqual(store.state.chats.map(\.id), ["2", "1"])
        let recordedQueries = await api.recordedChatQueries()
        XCTAssertEqual(recordedQueries, [ListChatsQuery(archived: false)])
    }

    func testLoadFailureCanRetry() async {
        let api = FakeChatAPI(chatResults: [
            .failure(FakeChatAPIError.failed), .success(ListChatsResponse(chats: [])),
        ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})

        await store.loadActiveChats()
        XCTAssertEqual(store.state.chatListLoadPhase, .failed)

        await store.loadActiveChats()
        XCTAssertEqual(store.state.chatListLoadPhase, .loaded)
        XCTAssertTrue(store.state.chats.isEmpty)
    }

    func testInvalidTokenEndsSession() async {
        let api = FakeChatAPI(chatResults: [.failure(APIError.invalidToken)])
        var invalidTokenCalls = 0
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api),
            onInvalidToken: { invalidTokenCalls += 1 })

        await store.loadActiveChats()

        XCTAssertEqual(store.state.chatListLoadPhase, .failed)
        XCTAssertEqual(invalidTokenCalls, 1)
    }

    func testResetClearsStateAndIgnoresPriorRequest() async {
        let api = FakeChatAPI(suspendChatRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})

        let loadTask = Task { await store.loadActiveChats() }
        await api.waitForChatRequest()
        store.reset()
        await api.resumeChatRequest(with: .success(ListChatsResponse(chats: [chat(id: "stale")])))
        await loadTask.value

        XCTAssertEqual(store.state.chatListLoadPhase, .idle)
        XCTAssertTrue(store.state.chats.isEmpty)
    }

    func testOnlineAutomaticReadBypassesBlockedCacheTailAndOtherScopeReplay() async throws {
        let savedKey = ConversationKey(chatID: "saved")
        let visibleKey = ConversationKey(chatID: "visible")
        let savedTarget = MessageID(9)
        let visibleTarget = MessageID(15)
        let api = FakeChatAPI(
            readResults: [.success(.init(lastReadMessageId: visibleTarget, unreadCount: 0))],
            suspendStateRequests: true)
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        try await db.recordPendingRead(savedKey, base: nil, target: savedTarget)
        let replay = try XCTUnwrap(store.replayPendingReads())
        await api.waitForStateRequest()

        let cacheGate = FakeChatAPI(suspendStateRequests: true)
        let hold = try XCTUnwrap(
            cache.accessPendingReads { _ in
                try await cacheGate.chatReadState(chatID: "cache-gate")
            })
        await cacheGate.waitForStateRequest()

        let finished = expectation(
            description: "Online acknowledgement while cache and replay are blocked")
        let read = Task {
            defer { finished.fulfill() }
            try await store.recordAutomaticRead(visibleKey, target: visibleTarget)
        }
        await fulfillment(of: [finished], timeout: 2)
        let writes = await api.recordedReadRequests()
        let stateGETs = await api.recordedStateRequests()
        let messageGETs = await api.recordedReadTargetLookups()

        await cacheGate.resumeStateRequest(with: .init(lastReadMessageId: nil, unreadCount: 0))
        await api.resumeStateRequest(with: .init(lastReadMessageId: savedTarget, unreadCount: 0))
        _ = try await hold.value
        try await read.value
        await replay.value
        XCTAssertEqual(writes, ["visible::15"])
        XCTAssertEqual(stateGETs, ["saved:"])
        XCTAssertTrue(messageGETs.isEmpty)
    }

    func testTransientOnlineAutomaticReadPersistsAndVerifiesBeforeReplay() async throws {
        let key = ConversationKey(chatID: "chat")
        let base = MessageID(3)
        let target = MessageID(19)
        let api = FakeChatAPI(
            readResults: [.failure(APIError.transport(URLError(.networkConnectionLost)))],
            stateResults: [
                .success(.init(lastReadMessageId: base, unreadCount: 8)),
                .success(.init(lastReadMessageId: target, unreadCount: 0)),
            ])
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        _ = try await store.conversationReadState(chatID: key.chatID, threadID: key.threadID)
        try await store.recordAutomaticRead(key, target: target)

        let pending = try await db.pendingRead(key)
        let initialStates = await api.recordedStateRequests()
        XCTAssertEqual(pending?.base, base)
        XCTAssertEqual(pending?.target, target)
        XCTAssertEqual(initialStates, ["chat:"])

        let replay = try XCTUnwrap(store.replayPendingReads())
        await replay.value
        let cleared = try await cache.read { try await $0.pendingRead(key) }
        let writes = await api.recordedReadRequests()
        let states = await api.recordedStateRequests()
        XCTAssertNil(cleared)
        XCTAssertEqual(
            writes, ["chat::19"], "The verified cursor already covers the uncertain write")
        XCTAssertEqual(states, ["chat:", "chat:"])
    }

    func testOfflineVisibleReadsCoalesceAndReplayAfterRefreshingScopedState() async throws {
        let base = MessageID(3)
        let target = MessageID(19)
        let key = ConversationKey(chatID: "chat")
        let readingAPI = FakeChatAPI(stateResults: [
            .success(.init(lastReadMessageId: base, unreadCount: 8))
        ])
        let (store, queue, cache, db) = try await makeDurableReadStore(api: readingAPI)
        _ = try await store.conversationReadState(chatID: key.chatID, threadID: key.threadID)
        queue.setNetworkReachable(false)
        try await store.recordAutomaticRead(key, target: MessageID(12))
        try await store.recordAutomaticRead(key, target: target)
        try await store.recordAutomaticRead(key, target: MessageID(18))
        XCTAssertNil(store.replayPendingReads())
        let offlineRequests = await readingAPI.recordedReadRequests()
        XCTAssertTrue(offlineRequests.isEmpty)
        let saved = try await db.pendingRead(key)
        XCTAssertEqual(saved?.base, base)
        XCTAssertEqual(saved?.target, target)
        store.reset()

        let retryAPI = FakeChatAPI(
            readResults: [.failure(APIError.transport(URLError(.networkConnectionLost)))],
            stateResults: [
                .success(.init(lastReadMessageId: base, unreadCount: 8)),
                .success(.init(lastReadMessageId: target, unreadCount: 0)),
            ])
        let message = try TimelineTestFixtures.message(id: target.rawValue, senderID: 2, at: 19)
        await retryAPI.setNotificationMessage(message)
        let restored = ChatStore(
            apiClient: retryAPI, outgoingQueue: testOutgoingQueue(apiClient: retryAPI),
            historyCache: cache,
            onInvalidToken: {})
        defer { restored.reset() }
        let attempt = try XCTUnwrap(restored.replayPendingReads())
        _ = restored.replayPendingReads()
        await attempt.value
        let retryable = try await db.pendingRead(key)
        XCTAssertEqual(retryable, saved)
        let firstStates = await retryAPI.recordedStateRequests()
        let firstReads = await retryAPI.recordedReadRequests()
        XCTAssertEqual(firstStates, ["chat:"])
        XCTAssertEqual(firstReads, ["chat::19"])

        // The first HTTP response was lost, but the fresh primary covers the
        // target. A reconnect must not send it again or move to a different row.
        let reconnect = try XCTUnwrap(restored.replayPendingReads())
        await reconnect.value
        let cleared = try await cache.read { try await $0.pendingRead(key) }
        let reads = await retryAPI.recordedReadRequests()
        XCTAssertNil(cleared)
        XCTAssertEqual(reads, ["chat::19"])
    }

    func testNegotiatedOfflineReplayUsesScopedAdvanceAndClearsOnlyConfirmedTarget() async throws {
        let key = ConversationKey(chatID: "1", threadID: "10")
        let scope = ConversationRef(chatId: key.chatID, threadId: MessageID(10))
        let base = MessageID(11)
        let target = MessageID(19)
        let api = FakeChatAPI()
        await api.configureUnread(
            state: .init(
                conversation: scope, category: .thread, archived: false, muted: false,
                subscribed: true, lastReadMessageId: base, unreadMessageCount: 1),
            progress: .init(lastReadMessageId: target, caughtUp: true, personalRevision: 2))
        let message = try TimelineTestFixtures.message(
            id: target.rawValue, chatID: key.chatID, senderID: 2, at: 19,
            fields: ["replyRootId": "10"])
        await api.setNotificationMessage(message)
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }

        try await db.recordPendingRead(key, base: base, target: target)
        store.beginUnreadSyncAttempt()
        XCTAssertNil(store.replayPendingReads(), "Wait for connection-specific confirmation")
        store.negotiateUnreadSync(active: true)
        let replay = try XCTUnwrap(store.replayPendingReads())
        await replay.value

        let legacyReads = await api.recordedReadRequests()
        let legacyStates = await api.recordedStateRequests()
        let advances = await api.advanceUnreadRequests
        let saved = try await cache.read { try await $0.pendingRead(key) }
        XCTAssertTrue(legacyReads.isEmpty)
        XCTAssertTrue(legacyStates.isEmpty)
        XCTAssertEqual(advances.map(\.scope), [scope])
        XCTAssertEqual(advances.map(\.target), [target])
        XCTAssertNil(saved)
    }

    func testNegotiatedPeerCursorDoesNotRegressAndClearsOnPrivacy() async throws {
        let api = FakeChatAPI()
        let row = ChatListItem(id: "1", unreadCount: 0, archived: false, kind: .dm)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.retainChatForNavigation(row)
        store.beginUnreadSyncAttempt()
        store.negotiateUnreadSync(active: true)
        let key = ConversationKey(chatID: row.id)
        let cursor = MessageID(7)
        await store.applyRealtimeEvent(
            .readReceiptChanged(
                .init(
                    chatId: row.id, readerUid: 2, peerLastReadMessageId: cursor, personalRevision: 9
                )),
            currentUserID: 1)
        await store.applyRealtimeEvent(
            .readReceiptChanged(
                .init(
                    chatId: row.id, readerUid: 2, peerLastReadMessageId: MessageID(6),
                    personalRevision: 7)),
            currentUserID: 1)
        XCTAssertEqual(store.listReadReceipts.values[key], cursor)
        await store.applyRealtimeEvent(
            .readReceiptChanged(.init(chatId: row.id, privacyChanged: true)),
            currentUserID: 1)
        await store.applyRealtimeEvent(
            .readReceiptChanged(
                .init(
                    chatId: row.id, readerUid: 2, peerLastReadMessageId: cursor, personalRevision: 9
                )),
            currentUserID: 1)
        XCTAssertNil(store.listReadReceipts.values[key])
    }

    func testDurableReadDiscardsRewoundBaseAndRefetchesAfterMissingTarget() async throws {
        let key = ConversationKey(chatID: "chat")
        let base = MessageID(5)
        let target = MessageID(10)
        let api = FakeChatAPI(stateResults: [
            .success(.init(lastReadMessageId: nil, unreadCount: 7)),
            .success(.init(lastReadMessageId: nil, unreadCount: 7)),
            .success(.init(lastReadMessageId: MessageID(2), unreadCount: 3)),
        ])
        await api.setNotificationMessageError(.http(status: 404, body: Data()))
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }

        try await db.recordPendingRead(key, base: base, target: target)
        let rewind = try XCTUnwrap(store.replayPendingReads())
        await rewind.value
        let stale = try await cache.read { try await $0.pendingRead(key) }
        XCTAssertNil(stale)

        try await db.recordPendingRead(key, base: nil, target: target)
        let missingTarget = try XCTUnwrap(store.replayPendingReads())
        await missingTarget.value
        let missing = try await cache.read { try await $0.pendingRead(key) }
        let states = await api.recordedStateRequests()
        let reads = await api.recordedReadRequests()
        XCTAssertNil(missing)
        XCTAssertEqual(states, ["chat:", "chat:", "chat:"])
        XCTAssertTrue(reads.isEmpty)
    }

    func testAcceptedMarkUnreadFencesDurableReadWaitingForFreshState() async throws {
        let key = ConversationKey(chatID: "chat")
        let message = try TimelineTestFixtures.message(id: 10, senderID: 2, at: 10)
        let row = ChatListItem(
            id: key.chatID, unreadCount: 0, lastReadMessageId: message.id,
            lastMessage: message.replyPreview, archived: false, kind: .dm)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [row]))],
            unreadResults: [.success(.init(lastReadMessageId: nil, unreadCount: 1))],
            suspendStateRequests: true)
        let (store, _, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        await store.loadActiveChats()
        try await db.recordPendingRead(key, base: nil, target: message.id)
        let replaying = try XCTUnwrap(store.replayPendingReads())
        await api.waitForStateRequest()

        await store.performListAction(.markUnread, conversation: key)
        let saved = try await cache.read { try await $0.pendingRead(key) }
        XCTAssertNil(saved)
        await api.resumeStateRequest(with: .init(lastReadMessageId: message.id, unreadCount: 0))
        await replaying.value
        XCTAssertNil(store.state.chats.first?.lastReadMessageId)
        let reads = await api.recordedReadRequests()
        XCTAssertTrue(reads.isEmpty)
    }

    func testDurableReadInvalidatesDeletedTargetsAndRevokedChats() async throws {
        let chat = ConversationKey(chatID: "chat")
        let thread = ConversationKey(chatID: "chat", threadID: "1")
        let message = try TimelineTestFixtures.message(id: 10, senderID: 2, at: 10)
        let api = FakeChatAPI(stateResults: [.failure(APIError.http(status: 403, body: Data()))])
        let (store, queue, cache, db) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        queue.setNetworkReachable(false)
        try await store.recordAutomaticRead(chat, target: message.id)
        await store.applyRealtimeEvent(
            .messageDeleted(message.redactedForDeletion()), currentUserID: 1)
        let deleted = try await cache.read { try await $0.pendingRead(chat) }
        XCTAssertNil(deleted)
        try await store.recordAutomaticRead(chat, target: MessageID(11))
        try await store.recordAutomaticRead(thread, target: MessageID(12))

        store.setForegroundActive(false)
        queue.setNetworkReachable(true)
        store.setForegroundActive(true)
        let replay = try XCTUnwrap(store.replayPendingReads())
        await replay.value
        let revoked = try await cache.read { try await $0.pendingReads() }
        let reads = await api.recordedReadRequests()
        XCTAssertTrue(revoked.isEmpty)
        XCTAssertTrue(reads.isEmpty)
    }

    func testManualConversationRetryOverridesOnlyTheRequestedPathAndRequiresAuthorization()
        async throws
    {
        let api = FakeChatAPI(chatResults: [.success(.init(chats: [chat(id: "fresh")]))])
        let (store, queue, _, _) = try await makeDurableReadStore(api: api)
        defer { store.reset() }
        var validationRetries = 0
        store.onRetrySessionValidation = { validationRetries += 1 }
        queue.setNetworkReachable(false)
        store.setNetworkAuthorized(false)
        await store.retryConversations(chats: true, threads: false, archived: false)
        XCTAssertEqual(validationRetries, 1)
        let unauthorized = await api.recordedChatQueries()
        XCTAssertTrue(unauthorized.isEmpty)

        store.setNetworkAuthorized(true)
        await store.loadActiveChats()
        await store.retryConversations(chats: true, threads: false, archived: false)
        await store.refreshArchivedChats()
        let chats = await api.recordedChatQueries()
        let threads = await api.recordedThreadQueries()
        XCTAssertFalse(store.canFetchHistory)
        XCTAssertEqual(chats.map(\.archived), [false])
        XCTAssertTrue(threads.isEmpty)
        XCTAssertEqual(store.state.chats.map(\.id), ["fresh"])
    }

    private func makeDurableReadStore(api: FakeChatAPI) async throws
        -> (ChatStore, OutgoingMessageQueue, AccountHistoryCache, ChahuaLocalStore)
    {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "DurableRead-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let db = try await Task.detached { try ChahuaLocalStore(directory: directory, userID: 1) }
            .value
        let owner = AccountLocalStoreOwner { _ in db }
        let cache = AccountHistoryCache(owner: owner)
        cache.setSession(uid: 1)
        owner.setSession(uid: 1)
        let queue = testOutgoingQueue(apiClient: api)
        let store = ChatStore(
            apiClient: api, outgoingQueue: queue, historyCache: cache, onInvalidToken: {})
        return (store, queue, cache, db)
    }

    func testFreshEnqueuePermissionIsReusedUntilPathLoss() async throws {
        let api = FakeChatAPI()
        let (store, queue, _, _) = try await makeDurableReadStore(api: api)
        let key = ConversationKey(chatID: "chat")
        await api.setConversationPageMetadata(
            group: .init(id: key.chatID, myRole: .admin, kind: .group))
        try await store.prepareForwardDestination(key)

        // No new permission request can succeed after the fixture changes.
        await api.setConversationPageMetadata(
            group: .init(id: "other", myRole: .admin, kind: .group))
        let authorize = try XCTUnwrap(queue.authorizeWrite)
        try await authorize(key.chatID, nil)

        queue.setNetworkReachable(false)
        queue.setNetworkReachable(true)
        do {
            try await authorize(key.chatID, nil)
            XCTFail("A restored path must not reuse the pre-outage permission")
        } catch APIError.unavailable {}
    }

    func testOfflineSubmitUsesOnlyTheLastResolvedDestinationDecision() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try ChahuaLocalStore(directory: directory, userID: 1)
        let key = ConversationKey(chatID: "allowed")
        let epoch = try await db.cacheEpoch()
        try await db.cacheSendDecision(true, in: key, epoch: epoch)
        try await db.cacheSendDecision(false, in: .init(chatID: "denied"), epoch: epoch)
        let owner = AccountLocalStoreOwner { _ in db }
        let cache = AccountHistoryCache(owner: owner)
        let api = FakeChatAPI()
        let queue = OutgoingMessageQueue(apiClient: api, storage: owner, onInvalidToken: {})
        let store = ChatStore(
            apiClient: api, outgoingQueue: queue, historyCache: cache, onInvalidToken: {})
        cache.setSession(uid: 1)
        store.setNetworkAuthorized(false)
        await queue.activate(uid: 1)

        try await queue.enqueueIndependentText(chatID: key.chatID, text: "A")
        try await queue.enqueueIndependentText(chatID: key.chatID, text: "B")
        let remove = try XCTUnwrap(queue.snapshots[key]?.outgoing.last)
        try await queue.removeOutgoing(chatID: key.chatID, itemID: remove.clientGeneratedID)
        for unavailable in [
            ConversationKey(chatID: "denied"), .init(chatID: key.chatID, threadID: "20"),
        ] {
            do {
                try await queue.enqueueIndependentText(
                    chatID: unavailable.chatID, threadID: unavailable.threadID,
                    text: "Never submitted")
                XCTFail("A different destination must not inherit the saved write decision")
            } catch SpeakingWriteError.unavailable {}
        }
        await store.applyRealtimeEvent(
            .groupSpeakingModeChanged(.init(chatId: key.chatID, speakingMode: .readOnly)),
            currentUserID: 1)
        do {
            try await queue.enqueueIndependentText(chatID: key.chatID, text: "Never submitted")
            XCTFail("An invalidated decision must not authorize a new send")
        } catch SpeakingWriteError.unavailable {}
        let persisted = try await cache.read { try await $0.cachedScopeContext(key) }
        let outgoing = try await db.load()
        XCTAssertNil(persisted?.canSend)
        XCTAssertEqual(outgoing.flatMap(\.outgoing).map(\.text), ["A"])
        XCTAssertEqual(outgoing.first?.outgoing.first?.state, .pending)
        await queue.deactivate()
    }

    func testOfflineListHydratesBoundedPagesAndKeepsThemThroughFailedRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "OfflineList-\(UUID().uuidString)", isDirectory: true)
        let db = try await Task.detached {
            try ChahuaLocalStore(directory: directory, userID: 1)
        }.value
        let epoch = try await db.cacheEpoch()
        let items: [CachedConversation] = (1...51).map { index in
            .chat(
                .init(
                    id: "saved-\(index)", name: "Cached \(index)",
                    lastMessageAt: Date(timeIntervalSince1970: Double(100 - index)),
                    unreadCount: 42, unreadMentions: 12, unreadReactions: 13,
                    lastReadMessageId: MessageID(4), peerLastReadMessageId: MessageID(5),
                    archived: false, kind: .dm))
        }
        try await db.cacheList(
            .activeChats, items: items, seen: Set(items.map(\.key)), epoch: epoch)
        try await db.cacheList(.archivedChats, items: [], seen: [], epoch: epoch)

        let owner = AccountLocalStoreOwner { _ in db }
        let cache = AccountHistoryCache(owner: owner)
        cache.setSession(uid: 1)
        owner.setSession(uid: 1)
        let api = FakeChatAPI(suspendChatRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), historyCache: cache,
            onInvalidToken: {})
        defer {
            store.reset()
            try? FileManager.default.removeItem(at: directory)
        }
        store.setNetworkAuthorized(false)
        var receiptPageCounts: [Int] = []
        let receipts = store.listReadReceipts.$values.dropFirst().sink {
            receiptPageCounts.append($0.count)
        }
        await store.loadActiveChats()
        await store.loadArchivedChats()

        XCTAssertEqual(store.state.chatListLoadPhase, .idle)
        XCTAssertEqual(store.state.listAvailability[.activeChats], .cached(complete: true))
        XCTAssertEqual(store.state.listAvailability[.archivedChats], .cached(complete: true))
        XCTAssertEqual(store.state.chats.map(\.id), (1...50).map { "saved-\($0)" })
        XCTAssertTrue(store.state.archivedChats.isEmpty)
        XCTAssertTrue(store.state.savedListHasMore.contains(.activeChats))
        XCTAssertEqual(store.state.unreadBadgeCount(), 2_100)
        XCTAssertNil(store.state.appBadgeCount)
        XCTAssertEqual(store.state.chats.first?.unreadMentions, 12)
        XCTAssertEqual(store.state.chats.first?.unreadReactions, 13)
        XCTAssertEqual(store.state.chats.first?.peerLastReadMessageId, MessageID(5))
        XCTAssertEqual(store.listReadReceipts.values[.init(chatID: "saved-1")], MessageID(5))
        XCTAssertEqual(store.state.chats.first?.lastReadMessageId, MessageID(4))
        let offlineRequests = await api.recordedChatQueries()
        XCTAssertTrue(offlineRequests.isEmpty)

        var sawPageLoading = false
        var firstPublicationWithLastRow: ChatState?
        let publications = store.$state.dropFirst().sink {
            if $0.savedListPagePhases[.activeChats] == .loading {
                sawPageLoading = true
            }
            if $0.chats.last?.id == "saved-51", firstPublicationWithLastRow == nil {
                firstPublicationWithLastRow = $0
            }
        }
        await store.loadMoreSavedConversations(chats: true, threads: false, archived: false)
        XCTAssertEqual(store.state.chats.last?.id, "saved-51")
        XCTAssertFalse(store.state.savedListHasMore.contains(.activeChats))
        XCTAssertTrue(sawPageLoading)
        XCTAssertEqual(firstPublicationWithLastRow?.savedListPagePhases[.activeChats], .loaded)
        XCTAssertNil(firstPublicationWithLastRow?.savedListCursors[.activeChats])
        XCTAssertEqual(receiptPageCounts, [50, 51], "Each cache page publishes its receipts once")
        withExtendedLifetime((receipts, publications)) {}

        store.setNetworkAuthorized(true)
        let refresh = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        await api.resumeChatRequest(
            with: .success(
                .init(
                    chats: [
                        .init(
                            id: "saved-1", name: "Fresh metadata", unreadCount: 0,
                            archived: false, kind: .dm)
                    ],
                    nextCursor: "next")))
        await api.waitForChatRequest()
        XCTAssertEqual(store.state.chats.first?.name, "Fresh metadata")
        XCTAssertEqual(store.state.chats.count, 51)
        await api.resumeChatRequest(with: .failure(APIError.unavailable))
        await refresh.value
        XCTAssertEqual(store.state.chatListLoadPhase, .failed)
        XCTAssertEqual(store.state.chats.count, 51)
        XCTAssertEqual(store.state.listAvailability[.activeChats], .server(complete: false))
        let saved = try await cache.read { try await $0.cachedList(.activeChats, limit: 100) }
        XCTAssertEqual(saved?.items.count, 51)
        XCTAssertEqual(saved?.complete, true)

        let completeRefresh = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        await api.resumeChatRequest(with: .success(.init(chats: [])))
        await completeRefresh.value
        XCTAssertTrue(store.state.chats.isEmpty)
        XCTAssertEqual(store.state.listAvailability[.activeChats], .server(complete: true))
        let emptied = try await cache.read { try await $0.cachedList(.activeChats) }
        XCTAssertEqual(emptied?.items.count, 0)
        XCTAssertEqual(emptied?.complete, true)
    }

    func testConversationListAutomaticallyPagesPastFilteredRowsInActiveAndArchive() async throws {
        for archived in [false, true] {
            let (store, _, _, db) = try await makeDurableReadStore(api: FakeChatAPI())
            let scope: CachedListScope = archived ? .archivedChats : .activeChats
            let items: [CachedConversation] = (1...101).map { index in
                .chat(
                    .init(
                        id: "cached-\(index)", name: "Conversation \(index)",
                        lastMessageAt: Date(timeIntervalSince1970: Double(200 - index)),
                        unreadCount: 0, archived: archived, kind: index == 101 ? .group : .dm))
            }
            let epoch = try await db.cacheEpoch()
            try await db.cacheList(scope, items: items, seen: Set(items.map(\.key)), epoch: epoch)
            store.setNetworkAuthorized(false)
            if archived { await store.loadArchivedChats() } else { await store.loadActiveChats() }
            XCTAssertTrue(store.state.savedListHasMore.contains(scope))
            let root = ChatListView(
                store: store, drafts: store.drafts, currentUserID: 1,
                scope: .constant(.groups), archivedMode: archived, showThreadsInMessages: false,
                selectedConversationID: nil, onSelectConversation: { _ in }
            )
            .environment(\.isWideChatLayout, true)
            #if os(macOS)
                let host = NSHostingController(rootView: root.frame(width: 340, height: 480))
                host.sizingOptions = []
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 340, height: 480),
                    styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentViewController = host
                window.makeKeyAndOrderFront(nil)
                defer {
                    window.close()
                    store.reset()
                }
            #else
                let scene = try XCTUnwrap(
                    UIApplication.shared.connectedScenes.first as? UIWindowScene)
                let previous = scene.windows.first(where: \.isKeyWindow)
                let host = UIHostingController(rootView: root)
                let window = UIWindow(windowScene: scene)
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer {
                    window.isHidden = true
                    window.rootViewController = nil
                    previous?.makeKey()
                    store.reset()
                }
            #endif
            for _ in 0..<150 {
                if !store.state.savedListHasMore.contains(scope) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let chats = archived ? store.state.archivedChats : store.state.chats
            XCTAssertEqual(chats.count, 101, "The footer must advance even with no matching rows")
            XCTAssertEqual(chats.last?.id, "cached-101")
            XCTAssertEqual(chats.filter { $0.kind == .group }.map(\.id), ["cached-101"])
            XCTAssertFalse(store.state.savedListHasMore.contains(scope))
            XCTAssertEqual(store.state.savedListPagePhases[scope], .loaded)
        }
    }

    func testSavedListPagingFailureRetainsRowsAndWaitsForExplicitRetry() async throws {
        let (store, _, cache, db) = try await makeDurableReadStore(api: FakeChatAPI())
        defer { store.reset() }
        let rows = (1...51).map { CachedConversation.chat(chat(id: "\($0)")) }
        let epoch = try await db.cacheEpoch()
        try await db.cacheList(.activeChats, items: rows, seen: Set(rows.map(\.key)), epoch: epoch)
        store.setNetworkAuthorized(false)
        await store.loadActiveChats()
        let loaded = store.state.chats
        let cursor = try XCTUnwrap(store.state.savedListCursors[.activeChats])
        cache.setSession(uid: nil)
        await store.loadMoreSavedConversations(chats: true, threads: false, archived: false)
        XCTAssertEqual(store.state.chats, loaded)
        XCTAssertEqual(store.state.savedListCursors[.activeChats], cursor)
        XCTAssertEqual(store.state.savedListPagePhases[.activeChats], .failed)
        cache.setSession(uid: 1)
        await store.loadMoreSavedConversations(chats: true, threads: false, archived: false)
        XCTAssertEqual(store.state.chats, loaded, "Appearance must not retry a failed cursor")
        await store.loadMoreSavedConversations(
            chats: true, threads: false, archived: false, retry: true)
        XCTAssertEqual(store.state.chats.count, 51)
        XCTAssertFalse(store.state.savedListHasMore.contains(.activeChats))
        XCTAssertEqual(store.state.savedListPagePhases[.activeChats], .loaded)
    }

    private func chat(id: String, latest: MessageResponse? = nil) -> ChatListItem {
        ChatListItem(
            id: id, name: "Chat \(id)", lastMessageAt: latest?.createdAt, unreadCount: 0,
            lastMessage: latest?.replyPreview, archived: false, kind: .group)
    }

    func testRefreshReplacesLoadedAndEmptyListsAndRetainsRowsOnFailure() async {
        let api = FakeChatAPI(chatResults: [
            .success(ListChatsResponse(chats: [])),
            .success(ListChatsResponse(chats: [chat(id: "2")], nextCursor: "next")),
            .success(ListChatsResponse(chats: [chat(id: "2"), chat(id: "1")])),
            .failure(FakeChatAPIError.failed),
        ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        await store.loadActiveChats()
        await store.refreshActiveChats()
        XCTAssertEqual(store.state.chats.map(\.id), ["2", "1"])
        await store.refreshActiveChats()
        XCTAssertEqual(store.state.chats.map(\.id), ["2", "1"])
        XCTAssertEqual(store.state.chatListLoadPhase, .loaded)
        XCTAssertTrue(store.state.chatListRefreshFailed)
    }

    func testArchivedPaginationAndFailedRefreshPreserveBothModes() async throws {
        let active = chat(id: "active")
        let activeThread = try ScopeTestFixtures.thread(id: 1)
        let first = ChatListItem(id: "first", unreadCount: 2, archived: true, kind: .group)
        let second = ChatListItem(id: "second", unreadCount: 1, archived: true, kind: .group)
        let firstThread = try ScopeTestFixtures.thread(id: 2, archived: true)
        let secondThread = try ScopeTestFixtures.thread(id: 3, archived: true)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [active]))],
            threadResults: [.success(.init(threads: [activeThread]))],
            archivedChatResults: [
                .failure(APIError.unavailable),
                .success(.init(chats: [first], nextCursor: "next")),
                .success(.init(chats: [first, second])),
                .success(.init(chats: [second], nextCursor: "partial")),
                .failure(APIError.unavailable),
            ],
            archivedThreadResults: [
                .success(.init(threads: [firstThread], nextCursor: "next")),
                .success(.init(threads: [firstThread, secondThread])),
                .failure(APIError.unavailable),
            ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        await store.refreshActiveConversations()
        await store.loadArchivedChats()
        XCTAssertEqual(store.state.archivedChatListLoadPhase, .failed)
        XCTAssertEqual(store.state.chats, [active])
        XCTAssertEqual(store.state.threads, [activeThread])

        await store.loadArchivedChats()
        await store.loadArchivedThreads()
        XCTAssertEqual(store.state.archivedChats, [first, second])
        XCTAssertEqual(store.state.archivedThreads, [firstThread, secondThread])
        await store.refreshArchivedConversations()
        XCTAssertEqual(store.state.archivedChats, [second, first])
        XCTAssertEqual(store.state.archivedThreads, [firstThread, secondThread])
        XCTAssertEqual(store.state.archivedChatListLoadPhase, .loaded)
        XCTAssertEqual(store.state.archivedThreadListLoadPhase, .loaded)
        XCTAssertTrue(store.state.archivedChatListRefreshFailed)
        XCTAssertTrue(store.state.archivedThreadListRefreshFailed)
        XCTAssertEqual(store.state.chats, [active])
        XCTAssertEqual(store.state.threads, [activeThread])
        XCTAssertFalse(store.state.chatListRefreshFailed)
        XCTAssertFalse(store.state.threadListRefreshFailed)
    }

    func testUnarchiveFencesArchivedSnapshotAndNotificationSettingPreservesArchive() async throws {
        let archived = ChatListItem(
            id: "chat", unreadCount: 3, mutedUntil: .distantFuture, archived: true, kind: .group)
        let api = FakeChatAPI(
            notificationResults: [
                .success(
                    .init(
                        chatId: "chat", kind: .group, archived: true,
                        muteOverride: false, isMuted: false))
            ],
            archiveResults: [.success(())],
            suspendArchivedChatRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.cancelRealtimeRecovery() }
        let initial = Task { await store.loadArchivedChats() }
        await api.waitForChatRequest()
        await api.resumeChatRequest(with: .success(.init(chats: [archived])))
        await initial.value
        let refresh = Task { await store.refreshArchivedChats() }
        await api.waitForChatRequest()
        await store.performListAction(.unarchive, conversation: .init(chatID: "chat"))
        XCTAssertEqual(store.state.chats.first?.id, "chat")
        XCTAssertEqual(store.state.chats.first?.archived, false)
        XCTAssertEqual(store.state.chats.first?.mutedUntil, Date.distantFuture)
        XCTAssertTrue(store.state.archivedChats.isEmpty)
        await api.resumeChatRequest(with: .success(.init(chats: [archived])))
        await api.waitForChatRequest()
        XCTAssertTrue(store.state.archivedChats.isEmpty)
        await api.resumeChatRequest(with: .success(.init(chats: [])))
        await refresh.value

        await store.applyRealtimeEvent(
            .chatArchiveStateChanged(
                .init(
                    chatId: "chat", archived: true, mutedUntil: .distantFuture)), currentUserID: 1)
        XCTAssertTrue(store.state.chats.isEmpty)
        XCTAssertEqual(store.state.archivedChats, [archived])
        try await store.setNotificationSetting(chatID: "chat", request: .init(mode: .alwaysUnmuted))
        XCTAssertTrue(store.state.chats.isEmpty)
        XCTAssertEqual(store.state.archivedChats.first?.unreadCount, 3)
        XCTAssertEqual(store.state.archivedChats.first?.archived, true)
        XCTAssertNil(store.state.archivedChats.first?.mutedUntil)
    }

    func testResetIgnoresArchivedRequestErrorFromPreviousSession() async {
        let api = FakeChatAPI(suspendArchivedChatRequests: true)
        var expired = false
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api),
            onInvalidToken: { expired = true })
        let load = Task { await store.loadArchivedChats() }
        await api.waitForChatRequest()
        store.reset()
        await api.resumeChatRequest(with: .failure(APIError.invalidToken))
        await load.value
        XCTAssertFalse(expired)
        XCTAssertEqual(store.state.archivedChatListLoadPhase, .idle)
        XCTAssertFalse(store.state.isRefreshingArchivedChats)
        XCTAssertTrue(store.state.archivedChats.isEmpty)
    }

    func testRepeatedCursorRetainsPreviousSnapshot() async {
        let api = FakeChatAPI(chatResults: [
            .success(ListChatsResponse(chats: [chat(id: "original")])),
            .success(ListChatsResponse(chats: [chat(id: "partial")], nextCursor: "same")),
            .success(ListChatsResponse(chats: [], nextCursor: "same")),
        ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        await store.loadActiveChats()
        await store.refreshActiveChats()
        XCTAssertEqual(store.state.chats.map(\.id), ["partial", "original"])
        XCTAssertTrue(store.state.chatListRefreshFailed)
    }

    func testEventDuringRefreshRequiresTrailingSnapshot() async throws {
        let api = FakeChatAPI(suspendChatRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let load = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        let event = try JSONDecoder().decode(
            RealtimeServerEvent.self,
            from: Data(
                #"{"type":"chatArchiveStateChanged","payload":{"chatId":"1","archived":true}}"#.utf8
            )
        )
        await store.applyRealtimeEvent(event, currentUserID: 1)
        await api.resumeChatRequest(with: .success(ListChatsResponse(chats: [chat(id: "old")])))
        await api.waitForChatRequest()
        await api.resumeChatRequest(with: .success(ListChatsResponse(chats: [chat(id: "new")])))
        await load.value
        XCTAssertEqual(store.state.chats.map(\.id), ["new"])
    }

    func testOldSessionErrorCannotExpireReplacementSession() async {
        let api = FakeChatAPI(suspendChatRequests: true)
        var expired = false
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api),
            onInvalidToken: { expired = true })
        let load = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        store.reset()
        await api.resumeChatRequest(with: .failure(APIError.invalidToken))
        await load.value
        XCTAssertFalse(expired)
        XCTAssertEqual(store.state.chatListLoadPhase, .idle)
    }

    func testForegroundRefreshDoesNotReuseCanceledBackgroundSnapshot() async {
        let api = FakeChatAPI(suspendChatRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let oldRefresh = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        store.cancelRealtimeRecovery()
        await api.resumeChatRequest(with: .success(ListChatsResponse(chats: [chat(id: "stale")])))
        await oldRefresh.value
        XCTAssertTrue(store.state.chats.isEmpty)
        let foregroundRefresh = Task { await store.refreshActiveChats() }
        await api.waitForChatRequest()
        await api.resumeChatRequest(with: .success(ListChatsResponse(chats: [chat(id: "fresh")])))
        await foregroundRefresh.value
        XCTAssertEqual(store.state.chats.map(\.id), ["fresh"])
    }

    func testDeletionFailureRetainsContentAndSuccessRedactsSharedDraftReferences() async throws {
        let message = try TimelineTestFixtures.message(id: 1, at: 1, text: "private content")
        let api = FakeChatAPI(
            messageResults: ["chat": [.success(try TimelineTestFixtures.page([message]))]],
            deleteResults: [.failure(FakeChatAPIError.failed), .success(())])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages)
        await model.loadInitial()
        store.drafts.setDraftReply(message.replyPreview, chatID: "chat")
        store.drafts.setDraftReply(message.replyPreview, chatID: "chat", threadID: "thread")
        let failed = await store.deleteMessage(message)
        XCTAssertFalse(failed)
        XCTAssertEqual(store.drafts.draftReply(chatID: "chat"), message.replyPreview)
        let original = model.rows.compactMap { row -> MessageResponse? in
            guard case .message(let row) = row else { return nil }
            return row.entry.remoteMessage
        }.first
        XCTAssertEqual(original?.message, "private content")
        XCTAssertEqual(original?.isDeleted, false)

        let deleted = await store.deleteMessage(message)
        XCTAssertTrue(deleted)
        XCTAssertTrue(
            model.rows.isEmpty,
            "A successfully deleted message leaves neither a bubble nor its date separator")
        XCTAssertEqual(
            store.drafts.draftReply(chatID: "chat"), message.replyPreview.redactedForDeletion())
        XCTAssertEqual(
            store.drafts.draftReply(chatID: "chat", threadID: "thread"),
            message.replyPreview.redactedForDeletion())
    }

    func testAtomicRecallFailureKeepsContentAndRetryUsesOneBatchRequest() async throws {
        let messages = try [1, 2].map {
            try TimelineTestFixtures.message(id: UInt64($0), at: $0, text: "private \($0)")
        }
        let api = FakeChatAPI(
            messageResults: ["chat": [.success(try TimelineTestFixtures.page(messages))]])
        await api.setBulkDeleteResults([
            .failure(FakeChatAPIError.failed),
            .success(.init(chatId: "chat", messageIds: messages.map(\.id))),
        ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages)
        await model.loadInitial()
        store.drafts.setDraftReply(messages[0].replyPreview, chatID: "chat")
        do {
            _ = try await store.bulkRecallMessages(messages)
            XCTFail("The failed batch must not be reported as recalled")
        } catch {}
        XCTAssertEqual(
            model.rows.compactMap {
                if case .message(let row) = $0 { return row.entry.remoteMessage?.id }
                return nil
            }, messages.map(\.id))
        XCTAssertEqual(store.drafts.draftReply(chatID: "chat"), messages[0].replyPreview)
        let recalled = try await store.bulkRecallMessages(messages)
        XCTAssertEqual(recalled, Set(messages.map(\.id)))
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(
            store.drafts.draftReply(chatID: "chat"),
            messages[0].replyPreview.redactedForDeletion())
        let batches = await api.recordedBulkDeleteIDs()
        XCTAssertEqual(batches, [messages.map(\.id), messages.map(\.id)])
    }

    func testAtomicRecallRejectsMixedChatsDuplicatesAndOversizedBatchesBeforeSubmission()
        async throws
    {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let first = try TimelineTestFixtures.message(id: 1, at: 1)
        let other = MessageResponse(
            id: MessageID(2), chatId: "other", clientGeneratedId: "other", messageType: .text,
            sender: first.sender, createdAt: first.createdAt, message: "other")
        let oversized = try (1...101).map {
            try TimelineTestFixtures.message(id: UInt64($0), at: $0)
        }
        for batch in [[], [first, first], [first, other], oversized] {
            do {
                _ = try await store.bulkRecallMessages(batch)
                XCTFail("Invalid batches must not reach the server")
            } catch {}
        }
        let submitted = await api.recordedBulkDeleteIDs()
        XCTAssertTrue(submitted.isEmpty)
    }

    func testBackgroundSavedScopeFailureRetainsUnknownStateAndCanRetryInPlace() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        await store.savedMessages.ensure(chatID: "chat")
        XCTAssertFalse(store.savedMessages.hasLoaded(chatID: "chat"))
        XCTAssertFalse(store.savedMessages.isLoading(chatID: "chat"))
        XCTAssertNotNil(store.savedMessages.scopeError(chatID: "chat"))
        XCTAssertNil(store.savedMessages.errorMessage)
        let emptyPage = try JSONDecoder().decode(
            ListSavedMessagesResponse.self, from: Data(#"{"savedMessages":[]}"#.utf8))
        await api.setChatSavedResults([.success(emptyPage)])
        await store.savedMessages.ensure(chatID: "chat")
        XCTAssertTrue(store.savedMessages.hasLoaded(chatID: "chat"))
        XCTAssertNil(store.savedMessages.scopeError(chatID: "chat"))
        XCTAssertNil(store.savedMessages.errorMessage)
    }

    func testResetLocalDatabaseRebuildsAccountStorageWithoutDroppingOfflineSession() async throws {
        let uid: Int32 = 7391
        let otherUID = uid + 1
        let token = "test-reset-session"
        let namespace = "DatabaseReset-\(UUID().uuidString)"
        let profile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":\#(uid),"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let credentials = InMemorySessionTokenStorage(
            token: token, binding: .init(baseURL: namespace, token: token, profile: profile))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            namespace, isDirectory: true)
        let accountDirectory: @Sendable (Int32) -> URL = {
            directory.appendingPathComponent(String($0), isDirectory: true)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: namespace)
        }
        let key = ConversationKey(chatID: "chat")
        let seed = try ChahuaLocalStore(directory: accountDirectory(uid), userID: uid)
        let otherStore = try ChahuaLocalStore(
            directory: accountDirectory(otherUID), userID: otherUID)
        let date = Date(timeIntervalSince1970: 1)
        _ = try await seed.saveDraft(
            chatID: key.chatID, text: "Old draft", editRevision: 20, updatedAt: date)
        _ = try await seed.enqueueIndependentText(
            chatID: key.chatID, clientGeneratedID: "old-send", text: "Unsent", enqueuedAt: date)
        _ = try await seed.recordPendingRead(key, base: nil, target: MessageID(1))
        let message = try TimelineTestFixtures.message(
            id: 1, chatID: key.chatID, senderID: otherUID, at: 1, text: "Downloaded")
        let epoch = try await seed.cacheEpoch()
        try await seed.cacheChange(.create(message, key, adjoining: nil), epoch: epoch)
        let originalCachedBytes = try await seed.cachedMessageBytes()
        XCTAssertGreaterThan(originalCachedBytes, 0)
        try seed.close()
        _ = try await otherStore.saveDraft(
            chatID: key.chatID, text: "Other account", editRevision: 1, updatedAt: date)
        let attachment = accountDirectory(uid).appendingPathComponent("old-attachment")
        try Data("Attachment".utf8).write(to: attachment)

        let api = FakeChatAPI()
        let root = AppCompositionRoot(
            apiClient: api, authenticationClient: api, realtimeProvider: api,
            credentialLoginClient: PrototypeCredentialLoginClient(), tokenStorage: credentials,
            mediaNamespace: namespace, preferenceDefaults: defaults,
            localStoreDirectory: accountDirectory)
        root.sessionModel.setNetworkOpportunity(false)
        defer { root.realtimeCoordinator.setSession(uid: nil) }
        for _ in 0..<100 {
            if case .authenticated = root.sessionModel.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .authenticated = root.sessionModel.state else {
            return XCTFail("The stored test session did not restore")
        }
        let queue = root.chatStore.outgoingQueue
        await queue.activate(uid: uid)
        let preferences = root.chatStore.displayPreferences
        preferences.activate(uid: otherUID)
        preferences.setShowAllAvatars(true, for: otherUID)
        preferences.activate(uid: uid)
        preferences.setShowAllAvatars(true, for: uid)
        defaults.set("dark", forKey: AppAppearance.storageKey)
        defaults.set("test-client", forKey: "AuthenticationClientID")
        XCTAssertEqual(root.chatStore.drafts.draftText(chatID: key.chatID), "Old draft")
        XCTAssertEqual(queue.pendingMessages(chatID: key.chatID).map(\.text), ["Unsent"])

        await root.resetLocalDatabase(uid: uid)

        guard case .authenticated(let current) = root.sessionModel.state else {
            return XCTFail("Reset signed the account out")
        }
        let savedToken = await credentials.loadToken()
        let binding = await credentials.loadOfflineBinding()
        XCTAssertEqual(current.uid, uid)
        XCTAssertEqual(root.sessionModel.sessionValidation, .localOnly)
        XCTAssertEqual(savedToken, token)
        XCTAssertTrue(binding?.matches(baseURL: namespace, token: token) == true)
        XCTAssertFalse(root.chatStore.localDatabaseResetFailed)
        XCTAssertEqual(queue.storageState, .ready)
        XCTAssertEqual(root.chatStore.drafts.draftText(chatID: key.chatID), "")
        XCTAssertTrue(queue.pendingMessages(chatID: key.chatID).isEmpty)
        let fresh = try XCTUnwrap(root.localStorage.store)
        let cachedBytes = try await fresh.cachedMessageBytes()
        let pendingReads = try await fresh.pendingReads()
        XCTAssertEqual(cachedBytes, 0)
        XCTAssertTrue(pendingReads.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: attachment.path))
        XCTAssertEqual(preferences.values, ConversationDisplayValues())
        XCTAssertNil(defaults.object(forKey: AppAppearance.storageKey))
        XCTAssertEqual(defaults.string(forKey: "AuthenticationClientID"), "test-client")
        preferences.activate(uid: otherUID)
        XCTAssertTrue(preferences.values.showAllAvatars)
        preferences.activate(uid: uid)
        let otherDrafts = try await otherStore.load()
        XCTAssertEqual(otherDrafts.first?.draft.text, "Other account")

        try await queue.saveDraft(
            chatID: key.chatID, text: "New draft", editRevision: 1, updatedAt: date)
        let freshDrafts = try await fresh.load()
        XCTAssertEqual(freshDrafts.first?.draft.text, "New draft")
    }

    func testAuthenticatedSessionCanSaveAndRebindSnapshotsAfterAccountChange() async throws {
        let api = FakeChatAPI()
        let decoder = JSONDecoder()
        func profile(_ uid: Int32) throws -> MeResponse {
            try decoder.decode(
                MeResponse.self,
                from: Data(
                    #"{"uid":\#(uid),"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                        .utf8))
        }
        await api.setAuthenticatedProfile(try profile(1))
        let emptyPage = try decoder.decode(
            ListSavedMessagesResponse.self, from: Data(#"{"savedMessages":[]}"#.utf8))
        await api.setChatSavedResults([.success(emptyPage), .success(emptyPage)])
        let message = try TimelineTestFixtures.message(
            id: 1, senderID: 2, at: 1, text: "Captured text")
        let snapshotData = try JSONSerialization.data(withJSONObject: [
            "id": "saved-1", "originalMessageId": "1", "originalChatId": "chat",
            "originalSenderUid": 2, "originalCreatedAt": 0, "savedAt": 0,
            "messageType": "text", "message": "Captured text", "mentions": [], "attachments": [],
            "sender": try JSONSerialization.jsonObject(with: JSONEncoder().encode(message.sender)),
            "chat": ["id": "chat", "name": "Chat"], "canLocateContext": true,
        ])
        await api.setSaveResult(try decoder.decode(SavedMessageResponse.self, from: snapshotData))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "saved-bootstrap-\(UUID().uuidString)", isDirectory: true)
        let preferenceSuite = "BootstrapPreferences.\(UUID().uuidString)"
        let preferenceDefaults = try XCTUnwrap(UserDefaults(suiteName: preferenceSuite))
        addTeardownBlock { preferenceDefaults.removePersistentDomain(forName: preferenceSuite) }
        preferenceDefaults.set(false, forKey: "chat.list.showThreadsInMessages")
        preferenceDefaults.set(true, forKey: "chat.timeline.showAllAvatars")
        let root = AppCompositionRoot(
            apiClient: api, authenticationClient: api, realtimeProvider: api,
            credentialLoginClient: PrototypeCredentialLoginClient(),
            tokenStorage: InMemorySessionTokenStorage(token: "isolated-test-token"),
            mediaNamespace: directory.lastPathComponent,
            preferenceDefaults: preferenceDefaults,
            localStoreDirectory: { uid in
                directory.appendingPathComponent(String(uid), isDirectory: true)
            })
        var authenticatedPreferences: [(Int32, ConversationDisplayValues)] = []
        let preferenceObservation = root.sessionModel.$state.sink { state in
            if case .authenticated(let me) = state {
                authenticatedPreferences.append((me.uid, root.chatStore.displayPreferences.values))
            }
        }
        defer { preferenceObservation.cancel() }
        defer {
            root.realtimeCoordinator.setSession(uid: nil)
            root.chatStore.currentUserProfile = nil
            let queue = root.chatStore.outgoingQueue
            Task {
                await queue.deactivate()
                try? FileManager.default.removeItem(at: directory)
            }
        }
        for _ in 0..<100 {
            if case .authenticated = root.sessionModel.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .authenticated(let first) = root.sessionModel.state else {
            return XCTFail("The stored test session did not restore")
        }
        XCTAssertEqual(first.uid, 1)
        let firstValues = ConversationDisplayValues(
            showThreadsInMessages: false, showAllAvatars: true, showDmDetails: true)
        XCTAssertEqual(root.chatStore.displayPreferences.values, firstValues)
        XCTAssertEqual(authenticatedPreferences.first?.1, firstValues)
        let saved = root.chatStore.savedMessages
        await saved.ensure(chatID: "chat")
        #if os(iOS)
            let source = ScriptedTimelineSource(pages: [
                .success(try TimelineTestFixtures.page([message]))
            ])
            let previewModel = ConversationTimelineModel(
                chatID: "chat", currentUserID: first.uid, isGroupChat: true,
                source: source, messageStore: source.store)
            func menuRoot() -> some View {
                var actions = TimelineBubbleActions()
                actions.savedMessageIDs = saved.savedIDs(chatID: "chat")
                if saved.hasLoaded(chatID: "chat") {
                    actions.toggleSavedMessage = { message in
                        Task { await saved.toggle(message) }
                    }
                }
                return MessageInteractionHost(
                    model: previewModel, context: .init(canWrite: true), actions: actions
                ) { actions in
                    ConversationTimelineView(
                        model: previewModel, loadsInitialAutomatically: false, actions: actions)
                }
                .environment(\.scenePhase, .active)
            }
            let host = UIHostingController(rootView: menuRoot())
            let previewWindow = UIWindow(
                windowScene: try XCTUnwrap(
                    UIApplication.shared.connectedScenes.first as? UIWindowScene))
            previewWindow.rootViewController = host
            previewWindow.makeKeyAndVisible()
            defer {
                previewWindow.isHidden = true
                previewWindow.rootViewController = nil
                previewModel.close()
            }
            func bubbles(in view: UIView) -> [TimelineBubbleContentView] {
                (view as? TimelineBubbleContentView).map { [$0] }
                    ?? view.subviews.flatMap { bubbles(in: $0) }
            }
            await previewModel.loadInitial()
            for _ in 0..<100 {
                if !bubbles(in: previewWindow).isEmpty { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let bubble = try XCTUnwrap(bubbles(in: previewWindow).first)
            let action = try XCTUnwrap(bubble.accessibilityCustomActions?.first)
            XCTAssertTrue(try XCTUnwrap(action.actionHandler)(action))
            try await Task.sleep(for: .milliseconds(700))
            func captureMenu(_ name: String) {
                previewWindow.layoutIfNeeded()
                let attachment = XCTAttachment(
                    image: UIGraphicsImageRenderer(bounds: previewWindow.bounds).image { _ in
                        previewWindow.drawHierarchy(
                            in: previewWindow.bounds, afterScreenUpdates: true)
                    })
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            XCTAssertEqual(bubbles(in: previewWindow).count, 2)
            captureMenu("iOS Save menu after authenticated startup")
        #endif
        await saved.toggle(message)
        XCTAssertTrue(saved.isSaved(chatID: "chat", messageID: message.id))
        XCTAssertEqual(saved.items.first?.message, "Captured text")
        XCTAssertNil(saved.errorMessage)
        #if os(iOS)
            host.rootView = menuRoot()
            try await Task.sleep(for: .milliseconds(300))
            captureMenu("iOS saved menu after captured snapshot")
            previewWindow.isHidden = true
            previewWindow.rootViewController = nil
        #endif

        await api.setAuthenticatedProfile(try profile(2))
        await root.sessionModel.signIn(candidateJWT: "isolated-second-token")
        guard case .authenticated(let second) = root.sessionModel.state else {
            return XCTFail("The replacement test account did not authenticate")
        }
        XCTAssertEqual(second.uid, 2)
        XCTAssertEqual(root.chatStore.displayPreferences.activeUID, 2)
        XCTAssertEqual(root.chatStore.displayPreferences.values, ConversationDisplayValues())
        XCTAssertEqual(authenticatedPreferences.last?.1, ConversationDisplayValues())
        root.chatStore.displayPreferences.setShowDmDetails(false, for: 2)
        XCTAssertTrue(saved.items.isEmpty)
        XCTAssertFalse(saved.hasLoaded(chatID: "chat"))
        await saved.ensure(chatID: "chat")
        XCTAssertTrue(saved.hasLoaded(chatID: "chat"))
        XCTAssertFalse(saved.isSaved(chatID: "chat", messageID: message.id))
        XCTAssertNil(saved.scopeError(chatID: "chat"))
        await api.setAuthenticatedProfile(try profile(1))
        await root.sessionModel.signIn(candidateJWT: "isolated-return-token")
        XCTAssertEqual(root.chatStore.displayPreferences.activeUID, 1)
        XCTAssertEqual(root.chatStore.displayPreferences.values, firstValues)
        XCTAssertEqual(authenticatedPreferences.map(\.0), [1, 2, 1])
        XCTAssertEqual(authenticatedPreferences.last?.1, firstValues)
    }

    #if os(macOS)
        func testNativeMessageMenuSavesAndRemovesSnapshotAfterStatusLoads() async throws {
            // Use the existing native-test clock when no display link is available.
            let previousTickSource = TimelineDisplayScheduler.tickSource
            TimelineDisplayScheduler.tickSource = .runLoop
            defer { TimelineDisplayScheduler.tickSource = previousTickSource }
            let message = try TimelineTestFixtures.message(
                id: 1, senderID: 2, at: 1, text: "Original")
            let api = FakeChatAPI()
            let emptyPage = try JSONDecoder().decode(
                ListSavedMessagesResponse.self, from: Data(#"{"savedMessages":[]}"#.utf8))
            await api.setChatSavedResults([.success(emptyPage)])
            let snapshotData = try JSONSerialization.data(withJSONObject: [
                "id": "saved-1", "originalMessageId": "1", "originalChatId": "chat",
                "originalSenderUid": 2, "originalCreatedAt": 0, "savedAt": 0,
                "messageType": "text", "message": "Captured text",
                "mentions": [], "attachments": [],
                "sender": try JSONSerialization.jsonObject(
                    with: JSONEncoder().encode(message.sender)),
                "chat": ["id": "chat", "name": "Chat"], "canLocateContext": true,
            ])
            await api.setSaveResult(
                try JSONDecoder().decode(SavedMessageResponse.self, from: snapshotData))
            let store = ChatStore(
                apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {}
            )
            store.currentUserProfile = try JSONDecoder().decode(
                MeResponse.self,
                from: Data(
                    #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                        .utf8))
            await store.savedMessages.ensure(chatID: "chat")
            let source = ScriptedTimelineSource(pages: [
                .success(try TimelineTestFixtures.page([message]))
            ])
            let model = ConversationTimelineModel(
                chatID: "chat", currentUserID: 1, isGroupChat: true, source: source,
                messageStore: source.store)
            await model.loadInitial()
            let host = TimelineViewController(model: model)
            func refreshActions() {
                var actions = TimelineBubbleActions()
                actions.savedMessageIDs = store.savedMessages.savedIDs(chatID: "chat")
                actions.pendingSavedMessageIDs = store.savedMessages.pendingIDs(chatID: "chat")
                if store.savedMessages.hasLoaded(chatID: "chat") {
                    actions.toggleSavedMessage = { message in
                        Task {
                            await store.savedMessages.toggle(message)
                            refreshActions()
                        }
                    }
                }
                host.configure(
                    actions: actions, interactionContext: .init(canWrite: true, isAdmin: true),
                    mediaContext: nil, colorScheme: .light,
                    messageTextSize: MessageTextSizePreference.defaultValue,
                    appLanguage: AppLanguage.selected.rawValue,
                    showAllAvatars: ConversationTimelinePreferences.defaultShowAllAvatars,
                    showDmDetails: ConversationTimelinePreferences.defaultShowDmDetails,
                    unreadBadgeColor: .default, headerInset: 0, scrollHeaderInset: 0,
                    composerInset: 0,
                    isSplitResizing: false, isWideChatLayout: false)
            }
            refreshActions()
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 600, height: 650),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            window.setContentSize(CGSize(width: 600, height: 650))
            host.view.frame = CGRect(x: 0, y: 0, width: 600, height: 650)
            let overlayHost = TimelineInteractionOverlayHostView(frame: host.view.bounds)
            overlayHost.autoresizingMask = [.width, .height]
            host.view.addSubview(overlayHost)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            defer {
                host.tearDown()
                window.close()
                window.contentViewController = nil
                store.reset()
            }
            host.view.layoutSubtreeIfNeeded()

            func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
                (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants(type, in: $0) }
            }
            func waitUntil(_ ready: () -> Bool) async throws {
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while !ready(), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertTrue(ready(), "The native save workflow did not reach its expected state")
            }
            let content = try XCTUnwrap(window.contentView)
            func messageRow() -> TimelineRowView? {
                descendants(TimelineRowView.self, in: content).first {
                    $0.accessibilityCustomActions()?.first?.handler != nil
                }
            }
            try await waitUntil { messageRow() != nil }
            let frame = try XCTUnwrap(content.superview)
            func recordMenu(_ name: String) throws {
                let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
                let attachment = XCTAttachment(
                    data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                    uniformTypeIdentifier: "public.png")
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            func openMenu() throws {
                let row = try XCTUnwrap(messageRow())
                let action = try XCTUnwrap(row.accessibilityCustomActions()?.first?.handler)
                XCTAssertTrue(action())
                frame.layoutSubtreeIfNeeded()
            }
            try openMenu()
            let save = try XCTUnwrap(
                descendants(NSButton.self, in: frame).first {
                    $0.accessibilityLabel() == MessageMenuAction.save.label()
                })
            XCTAssertTrue(save.isEnabled)
            try recordMenu("Native Save menu")
            save.performClick(nil)
            try await waitUntil {
                store.savedMessages.isSaved(chatID: "chat", messageID: message.id)
            }
            XCTAssertEqual(store.savedMessages.items.first?.message, "Captured text")
            XCTAssertEqual(store.savedMessages.items.first?.originalMessageId, message.id)
            try await waitUntil {
                !descendants(TimelineActionOverlayView.self, in: frame).contains { !$0.isHidden }
            }
            try openMenu()
            let remove = try XCTUnwrap(
                descendants(NSButton.self, in: frame).first {
                    $0.accessibilityLabel() == MessageMenuAction.save.label(isSaved: true)
                })
            XCTAssertTrue(remove.isEnabled)
            try recordMenu("Native Remove Saved Message menu")
            remove.performClick(nil)
            try await waitUntil {
                !store.savedMessages.isSaved(chatID: "chat", messageID: message.id)
            }
            XCTAssertTrue(store.savedMessages.items.isEmpty)
            XCTAssertNil(store.savedMessages.errorMessage)
        }
    #endif

    func testDraftSubmissionIsDurableAndSharedAcrossStoreRestoration() async throws {
        let api = FakeChatAPI()
        let queue = testOutgoingQueue(apiClient: api)
        let store = ChatStore(apiClient: api, outgoingQueue: queue, onInvalidToken: {})
        await queue.activate(uid: 1)
        store.drafts.setDraftText("  hello\n世界  ", chatID: "chat")
        await store.drafts.flushDraft(chatID: "chat")
        let submitted = await store.drafts.submitDraft(chatID: "chat")
        XCTAssertTrue(submitted)
        XCTAssertEqual(store.drafts.draftText(chatID: "chat"), "")
        XCTAssertEqual(queue.pendingMessages(chatID: "chat").map(\.text), ["hello\n世界"])
        store.drafts.setDraftText("unsent draft", chatID: "other")
        await store.drafts.flushDraft(chatID: "other")
        await queue.deactivate()
        store.reset()
        await queue.activate(uid: 1)
        XCTAssertEqual(store.drafts.draftText(chatID: "other"), "unsent draft")
        XCTAssertEqual(store.drafts.draftText(chatID: "chat"), "")
        XCTAssertEqual(store.conversationMessages.pending(chatID: "chat").count, 1)
        await queue.deactivate()
    }

    func testOversizedTextRetainsDraftUntilOneThreadFileIsQueuedWithTheReply() async throws {
        let h = try await openDraftHarness()
        let reply = try TimelineTestFixtures.message(id: 12, at: 0).replyPreview
        let body = String(repeating: "茶", count: 21846)
        let wire = "  **Title**\n@[uid:123]\n" + body + "\n"
        let visible = "  **Title**\n@Ada\n" + body + "\n"
        h.store.drafts.setDraftText("other draft", chatID: "chat")
        h.store.drafts.setDraftText(wire, chatID: "chat", threadID: "12")
        h.store.drafts.setDraftReply(reply, chatID: "chat", threadID: "12")
        let rejected = await h.store.drafts.submitDraft(chatID: "chat", threadID: "12")
        XCTAssertFalse(rejected)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat", threadID: "12"), wire)
        XCTAssertFalse(h.store.drafts.draftSaveFailed)
        let sent = await h.store.drafts.submitDraft(
            chatID: "chat", threadID: "12", text: wire, textFile: (visible, "Title.txt"))
        XCTAssertTrue(sent)
        let items = h.queue.pendingMessages(chatID: "chat", threadID: "12")
        XCTAssertEqual(items.map(\.messageType), [.file])
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.replyToMessage?.id, reply.id)
        XCTAssertEqual(item.text, "")
        let file = try XCTUnwrap(item.attachments.first)
        XCTAssertEqual(file.fileName, "Title.txt")
        XCTAssertEqual(file.mimeType, "text/plain")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: file.sourcePath)), Data(visible.utf8))
        XCTAssertNil(h.store.drafts.draftReply(chatID: "chat", threadID: "12"))
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat", threadID: "12"), "")
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "other draft")
    }

    func testTypingBeforeStorageRestorationIsNotOverwritten() async throws {
        let api = FakeChatAPI()
        let queue = testOutgoingQueue(apiClient: api)
        let store = ChatStore(apiClient: api, outgoingQueue: queue, onInvalidToken: {})
        await queue.activate(uid: 1)
        try await queue.saveDraft(
            chatID: "chat", text: "old persisted", editRevision: 20, updatedAt: Date())
        await queue.deactivate()
        store.reset()
        store.drafts.setDraftText("new typing", chatID: "chat")
        await queue.activate(uid: 1)
        XCTAssertEqual(store.drafts.draftText(chatID: "chat"), "new typing")
        await store.drafts.flushDraft(chatID: "chat")
        await queue.deactivate()
        store.reset()
        await queue.activate(uid: 1)
        XCTAssertEqual(store.drafts.draftText(chatID: "chat"), "new typing")
        await queue.deactivate()
    }

    func testCompositionCancelsDebouncedSaveAndResumesWhenCommittedTextIsUnchanged() async throws {
        let h = try await openDraftHarness()
        h.store.drafts.setDraftText("already committed", chatID: "chat")
        await Task.yield()
        h.store.drafts.setDraftComposing(true, chatID: "chat")

        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(h.probe.draftWriteAttempts, 0)
        let duringComposition = try await h.localStore.load()
        XCTAssertTrue(duringComposition.isEmpty)

        h.store.drafts.setDraftText("already committed", chatID: "chat")
        h.store.drafts.setDraftComposing(false, chatID: "chat")
        try await waitForPersistedDraft("already committed", in: h)
    }

    func testCompositionDefersExplicitBackgroundAndRetryFlushesAndRefusesSubmission() async throws {
        let h = try await openDraftHarness()
        h.store.drafts.setDraftText("last persisted", chatID: "chat")
        await h.store.drafts.flushDraft(chatID: "chat")
        h.probe.draftWriteAttempts = 0
        h.probe.failDraftWrites = true
        h.store.drafts.setDraftComposing(true, chatID: "chat")
        h.store.drafts.setDraftText("final committed text", chatID: "chat")

        await h.store.drafts.flushDraft(chatID: "chat")
        await h.store.retryLocalStorage()
        h.store.setForegroundActive(false)
        let submitted = await h.store.drafts.submitDraft(chatID: "chat")
        try await Task.sleep(for: .milliseconds(650))

        XCTAssertFalse(submitted)
        XCTAssertEqual(h.probe.draftWriteAttempts, 0)
        XCTAssertEqual(h.probe.enqueueAttempts, 0)
        XCTAssertFalse(h.store.drafts.draftSaveFailed)
        XCTAssertEqual(h.queue.storageState, .ready)
        let duringComposition = try await h.localStore.load()
        XCTAssertEqual(duringComposition.first?.draft.text, "last persisted")
        XCTAssertTrue(duringComposition.flatMap(\.outgoing).isEmpty)

        h.probe.failDraftWrites = false
        h.store.drafts.setDraftComposing(false, chatID: "chat")
        try await waitForPersistedDraft("final committed text", in: h)
    }

    func testCompositionCommitAutosavesFinalTextWithoutExplicitFlush() async throws {
        let h = try await openDraftHarness()
        h.store.drafts.setDraftText("previous", chatID: "chat")
        await h.store.drafts.flushDraft(chatID: "chat")
        h.probe.draftWriteAttempts = 0
        h.store.drafts.setDraftComposing(true, chatID: "chat")
        h.store.drafts.setDraftText("你好，世界", chatID: "chat")

        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(h.probe.draftWriteAttempts, 0)
        let duringComposition = try await h.localStore.load()
        XCTAssertEqual(duringComposition.first?.draft.text, "previous")

        h.store.drafts.setDraftComposing(false, chatID: "chat")
        try await waitForPersistedDraft("你好，世界", in: h)
    }

    func testResetClearsCompositionAndCancelsDeferredSaveAcrossSessionRestoration() async throws {
        let h = try await openDraftHarness()
        h.store.drafts.setDraftComposing(true, chatID: "chat")
        h.store.drafts.setDraftText("discarded session", chatID: "chat")
        await h.store.drafts.flushDraft(chatID: "chat")
        h.store.drafts.setDraftComposing(false, chatID: "chat")
        h.store.reset()
        await h.queue.deactivate()
        await h.queue.activate(uid: 1)
        XCTAssertEqual(h.probe.draftWriteAttempts, 0)

        h.store.drafts.setDraftComposing(true, chatID: "chat")
        h.store.drafts.setDraftText("another discarded session", chatID: "chat")
        await h.store.drafts.flushDraft(chatID: "chat")
        h.store.reset()
        h.store.drafts.setDraftText("replacement session", chatID: "chat")
        try await waitForPersistedDraft("replacement session", in: h)

        let submitted = await h.store.drafts.submitDraft(chatID: "chat")
        XCTAssertTrue(submitted)
        let persisted = try await h.localStore.load()
        XCTAssertEqual(persisted.first?.draft.text, "")
        XCTAssertEqual(persisted.flatMap(\.outgoing).map(\.text), ["replacement session"])
    }

    func testEditsDuringLocalEnqueueSurviveItsClearedSnapshotAndAutosave() async throws {
        let h = try await openDraftHarness()
        let reply = try TimelineTestFixtures.message(id: 1, at: 0).replyPreview
        h.store.drafts.setDraftReply(reply, chatID: "chat")
        h.store.drafts.setDraftText("send this", chatID: "chat")
        h.probe.onEnqueue = {
            h.store.drafts.setDraftText("next draft", chatID: "chat")
            h.store.drafts.setDraftReply(nil, chatID: "chat")
            await h.store.drafts.flushDraft(chatID: "chat")
            let duplicate = await h.store.drafts.submitDraft(chatID: "chat")
            XCTAssertFalse(duplicate)
        }
        defer { h.probe.onEnqueue = nil }

        let submitted = await h.store.drafts.submitDraft(chatID: "chat")
        XCTAssertTrue(submitted)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "next draft")
        XCTAssertNil(h.store.drafts.draftReply(chatID: "chat"))
        try await waitForPersistedDraft("next draft", in: h)
        let persisted = try await h.localStore.load()
        XCTAssertEqual(persisted.flatMap(\.outgoing).map(\.text), ["send this"])
        XCTAssertEqual(persisted.flatMap(\.outgoing).first?.replyToMessage, reply)
        XCTAssertNil(persisted.first?.draft.replyToMessage)
    }

    func testFailedLocalEnqueueKeepsDraftAndRetryEnqueuesExactlyOnce() async throws {
        let h = try await openDraftHarness()
        let reply = try TimelineTestFixtures.message(id: 1, at: 0).replyPreview
        h.store.drafts.setDraftReply(reply, chatID: "chat")
        h.store.drafts.setDraftText("keep this", chatID: "chat")
        await h.store.drafts.flushDraft(chatID: "chat")
        h.probe.failEnqueue = true
        let failed = await h.store.drafts.submitDraft(chatID: "chat", text: "modal caption")
        XCTAssertFalse(failed)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "keep this")
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), reply)
        XCTAssertTrue(h.store.drafts.draftSaveFailed)
        XCTAssertFalse(h.store.drafts.committingDrafts.contains(ConversationKey(chatID: "chat")))
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        let afterFailure = try await h.localStore.load()
        XCTAssertEqual(afterFailure.first?.draft.text, "keep this")
        XCTAssertEqual(afterFailure.first?.draft.replyToMessage, reply)
        XCTAssertTrue(afterFailure.flatMap(\.outgoing).isEmpty)

        h.probe.failEnqueue = false
        await h.store.retryLocalStorage()
        let retried = await h.store.drafts.submitDraft(chatID: "chat", text: "modal caption")
        XCTAssertTrue(retried)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "")
        XCTAssertNil(h.store.drafts.draftReply(chatID: "chat"))
        XCTAssertFalse(h.store.drafts.draftSaveFailed)
        let afterRetry = try await h.localStore.load()
        XCTAssertEqual(afterRetry.flatMap(\.outgoing).map(\.text), ["modal caption"])
        XCTAssertNil(afterRetry.first?.draft.replyToMessage)
        XCTAssertEqual(afterRetry.flatMap(\.outgoing).first?.replyToMessage, reply)
    }

    func testReplyOnlyDraftRestoresAndLocalReplyChangesSurviveStaleSnapshots() async throws {
        let h = try await openDraftHarness()
        let original = try TimelineTestFixtures.message(id: 1, at: 0).replyPreview
        let replacement = try TimelineTestFixtures.message(id: 2, at: 1).replyPreview
        h.store.drafts.setDraftReply(original, chatID: "chat")
        XCTAssertTrue(h.store.drafts.hasUnsavedWork)
        await h.store.drafts.flushAll()
        await h.queue.deactivate()
        h.store.reset()
        await h.queue.activate(uid: 1)
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), original)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "")

        h.store.drafts.setDraftReply(replacement, chatID: "chat")
        let stale = try XCTUnwrap(h.queue.snapshots[ConversationKey(chatID: "chat")])
        h.store.drafts.install(stale)
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), replacement)
        await h.store.drafts.flushDraft(chatID: "chat")
        let replaced = try await h.localStore.load()
        XCTAssertEqual(replaced.first?.draft.replyToMessage, replacement)

        h.store.drafts.setDraftText("keep text", chatID: "chat")
        h.store.drafts.setDraftReply(nil, chatID: "chat")
        h.store.drafts.install(try XCTUnwrap(h.queue.snapshots[ConversationKey(chatID: "chat")]))
        XCTAssertNil(h.store.drafts.draftReply(chatID: "chat"))
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "keep text")
        await h.store.drafts.flushDraft(chatID: "chat")
        let canceled = try await h.localStore.load()
        XCTAssertNil(canceled.first?.draft.replyToMessage)
        XCTAssertEqual(canceled.first?.draft.text, "keep text")
    }

    func testReplyRefreshUsesLiveEditsAndOnlyRedactsCoveredGaps() async throws {
        let h = try await openDraftHarness()
        let key = ConversationKey(chatID: "chat")
        let target = try TimelineTestFixtures.message(id: 5, at: 1, text: "original")
        let edited = target.replacingMessageText("updated")
        h.store.drafts.setDraftText("keep", chatID: "chat")
        h.store.drafts.setDraftReply(target.replyPreview, chatID: "chat")
        await h.store.applyRealtimeEvent(.messageUpdated(edited), currentUserID: 1)
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), edited.replyPreview)
        let first = try TimelineTestFixtures.message(id: 4, at: 0)
        let last = try TimelineTestFixtures.message(id: 6, at: 2)
        var window = TimelineWindow()
        let page = ListMessagesResponse(messages: [last], olderCursor: last.id)
        window.replace(with: page)
        h.store.drafts.reconcileReply(.recovered(page, query: .init(), window: window), key: key)
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), edited.replyPreview)
        let gap = ListMessagesResponse(
            messages: [first, last], olderCursor: first.id, newerCursor: last.id)
        window.replace(with: gap)
        let change = TimelineTargetChange.recovered(gap, query: .init(), window: window)
        h.store.drafts.reconcileReply(change, key: key)
        await h.store.applyRealtimeEvent(.messageUpdated(target), currentUserID: 1)
        XCTAssertEqual(
            h.store.drafts.draftReply(chatID: "chat"), edited.replyPreview.redactedForDeletion())
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "keep")
        if case .unchanged = change.resolve(MessageID(7)) {
        } else {
            XCTFail("Newer selection must survive")
        }
        if case .unchanged = change.resolve(MessageID(3)) {
        } else {
            XCTFail("Older selection must survive")
        }
    }

    func testDeletedReplyTargetsStayRedactedAfterOutboxRefresh() async throws {
        let h = try await openDraftHarness()
        let target = try TimelineTestFixtures.message(id: 1, at: 0, text: "private content")
        h.store.drafts.setDraftReply(target.replyPreview, chatID: "chat")
        h.store.drafts.setDraftText("queued answer", chatID: "chat")
        let submitted = await h.store.drafts.submitDraft(chatID: "chat")
        XCTAssertTrue(submitted)
        h.store.drafts.setDraftReply(target.replyPreview, chatID: "chat")
        h.store.drafts.setDraftText("next answer", chatID: "chat")

        await h.store.applyRealtimeEvent(.messageDeleted(target), currentUserID: 1)
        let redacted = target.replyPreview.redactedForDeletion()
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), redacted)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "next answer")
        await h.store.drafts.flushDraft(chatID: "chat")
        let pending = try XCTUnwrap(h.store.conversationMessages.pending(chatID: "chat").first)
        XCTAssertEqual(pending.replyToMessage, redacted)
        XCTAssertEqual(pending.body.replyToId, target.id)
        h.store.drafts.setDraftReply(target.replyPreview, chatID: "chat")
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), redacted)
    }

    func testForwardPickerBackChangeAndCancelNeverEnqueueOrModifyDrafts() async throws {
        let h = try await openDraftHarness()
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", at: 0)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let destinationReply = try TimelineTestFixtures.message(id: 1, chatID: "chat", at: 0)
        h.store.drafts.setDraftText("source draft", chatID: "source")
        h.store.drafts.setDraftReply(source.replyPreview, chatID: "source")
        h.store.drafts.setDraftText("destination draft", chatID: "chat")
        h.store.drafts.setDraftReply(destinationReply.replyPreview, chatID: "chat")
        await h.store.drafts.flushAll()
        let sourceDraft = try XCTUnwrap(
            h.queue.snapshots[ConversationKey(chatID: "source")]?.draft)
        let destinationDraft = try XCTUnwrap(
            h.queue.snapshots[ConversationKey(chatID: "chat")]?.draft)
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }

        try await chooseForwardDestination(.conversation(destination), in: model)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        model.changeDestination()
        XCTAssertNil(model.selectedTarget)
        try await chooseForwardDestination(.saved, in: model)
        model.changeDestination()
        XCTAssertNil(model.selectedTarget)
        try await chooseForwardDestination(.conversation(destination), in: model)
        model.stop()

        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "source").isEmpty)
        XCTAssertTrue(h.store.savedMessages.items.isEmpty)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "source"), "source draft")
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "source"), source.replyPreview)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "destination draft")
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), destinationReply.replyPreview)
        XCTAssertEqual(h.queue.snapshots[ConversationKey(chatID: "source")]?.draft, sourceDraft)
        XCTAssertEqual(h.queue.snapshots[ConversationKey(chatID: "chat")]?.draft, destinationDraft)
    }

    func testForwardPickerExplicitSendWaitsForServerAndPreservesBothDrafts() async throws {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(
            group: .init(
                id: "chat", myRole: .member, kind: .group, speakingMode: .unrestricted,
                mySpeakingMode: .unrestricted, effectiveSpeakingMode: .unrestricted))
        let h = try await openDraftHarness(api: api)
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", at: 0)
        let destinationReply = try TimelineTestFixtures.message(id: 1, chatID: "chat", at: 0)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        h.store.drafts.setDraftText("source draft", chatID: "source")
        h.store.drafts.setDraftReply(source.replyPreview, chatID: "source")
        h.store.drafts.setDraftText("destination draft", chatID: "chat")
        h.store.drafts.setDraftReply(destinationReply.replyPreview, chatID: "chat")
        await h.store.drafts.flushAll()
        let sourceDraft = try XCTUnwrap(
            h.queue.snapshots[ConversationKey(chatID: "source")]?.draft)
        let destinationDraft = try XCTUnwrap(
            h.queue.snapshots[ConversationKey(chatID: "chat")]?.draft)
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)

        model.comment = String(repeating: "é", count: 32769)
        model.send { XCTFail("An oversized comment cannot begin forwarding") }
        XCTAssertEqual(model.lengthPrompt?.oversized, true)
        XCTAssertNil(model.lengthPrompt?.fileName)
        XCTAssertFalse(model.isSubmitting)
        XCTAssertFalse(model.commentBlocked)
        model.comment = ""
        XCTAssertNil(model.lengthPrompt)

        let completed = expectation(description: "Explicit forward is server-confirmed")
        var completionCount = 0
        let onCompleted = {
            completionCount += 1
            completed.fulfill()
        }
        model.send(onCompleted: onCompleted)
        model.send(onCompleted: onCompleted)
        await api.waitForForwardRequests(1)
        XCTAssertEqual(completionCount, 0)
        XCTAssertTrue(model.isSubmitting)
        XCTAssertTrue(model.targetChangeBlocked)
        XCTAssertTrue(model.commentBlocked)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        let requests = await api.recordedForwardRequests()
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.sourceChatId, "source")
        XCTAssertEqual(request.messageIds, [source.id])
        let delivered = MessageResponse(
            id: MessageID(20), chatId: "chat", clientGeneratedId: request.clientGeneratedId,
            messageType: .text, sender: source.sender, createdAt: source.createdAt,
            message: source.message)
        await api.finishForwardRequest(
            0, with: .success(.init(message: delivered, messageId: delivered.id)))
        await fulfillment(of: [completed], timeout: 5)
        model.send(onCompleted: onCompleted)

        XCTAssertNil(model.failure)
        XCTAssertEqual(completionCount, 1)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        let sent = await api.recordedForwardRequests()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "source").isEmpty)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "source"), "source draft")
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "source"), source.replyPreview)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "destination draft")
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), destinationReply.replyPreview)
        XCTAssertEqual(h.queue.snapshots[ConversationKey(chatID: "source")]?.draft, sourceDraft)
        XCTAssertEqual(h.queue.snapshots[ConversationKey(chatID: "chat")]?.draft, destinationDraft)
        let durable = try await h.localStore.load()
        XCTAssertEqual(durable.first { $0.chatID == "source" }?.draft, sourceDraft)
        XCTAssertEqual(durable.first { $0.chatID == "chat" }?.draft, destinationDraft)
        XCTAssertTrue(durable.first { $0.chatID == "chat" }?.outgoing.isEmpty == true)
    }

    func testForwardPickerUncertainRetryFreezesTargetAndCommentAndEnqueuesCommentOnce() async throws
    {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(
            group: .init(id: "chat", myRole: .admin, kind: .group))
        let h = try await openDraftHarness(api: api)
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        h.store.rememberSendDecision(true, for: .init(chatID: "chat"))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", senderID: 2, at: 0)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        model.comment = "  Reply to @[uid:2]  "
        let failed = expectation(description: "Uncertain send remains retryable")
        let idle = model.$isSubmitting.dropFirst().first(where: { !$0 })
            .sink { _ in failed.fulfill() }
        let completed = expectation(description: "Matching server delivery completes")
        var completions = 0
        model.send {
            completions += 1
            completed.fulfill()
        }
        await api.waitForForwardRequests(1)
        await api.finishForwardRequest(0, with: .failure(APIError.transport(URLError(.timedOut))))
        await fulfillment(of: [failed], timeout: 5)
        idle.cancel()
        XCTAssertEqual(model.failure, .networkError)
        XCTAssertNotNil(model.sendFailureDescription)
        XCTAssertFalse(model.submitBlocked)
        XCTAssertTrue(model.targetChangeBlocked)
        XCTAssertTrue(model.commentBlocked)
        model.changeDestination()
        if case .conversation(let selected)? = model.selectedTarget {
            XCTAssertEqual(selected.id, destination.id)
        } else {
            XCTFail("Unresolved delivery must retain its destination")
        }
        XCTAssertEqual(model.comment, "  Reply to @[uid:2]  ")
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        h.store.conversationMessages.apply(.messageDeleted(source.redactedForDeletion()))
        XCTAssertNil(model.previewMessage)
        XCTAssertNotNil(
            model.sendFailureDescription, "An unresolved operation must remain retryable")
        XCTAssertFalse(model.submitBlocked)
        model.send {
            completions += 1
            completed.fulfill()
        }
        await api.waitForForwardRequests(2)
        let requests = await api.recordedForwardRequests()
        XCTAssertEqual(requests[0], requests[1], "Retry must use the identical operation")
        let wrongScope = MessageResponse(
            id: MessageID(21), chatId: "other", clientGeneratedId: requests[0].clientGeneratedId,
            messageType: .text,
            sender: .init(uid: 1, gender: 2, name: "Ada", avatarUrl: nil, userGroup: nil),
            createdAt: source.createdAt)
        h.store.conversationMessages.apply(.message(wrongScope))
        XCTAssertEqual(completions, 0)
        let delivered = MessageResponse(
            id: MessageID(22), chatId: "chat", clientGeneratedId: requests[0].clientGeneratedId,
            messageType: .text,
            sender: .init(uid: 1, gender: 2, name: "Ada", avatarUrl: nil, userGroup: nil),
            createdAt: source.createdAt)
        h.store.conversationMessages.apply(.message(delivered))
        await fulfillment(of: [completed], timeout: 5)
        await api.finishForwardRequest(1, with: .success(.init(messageId: delivered.id)))
        model.send { completions += 1 }
        XCTAssertEqual(completions, 1)
        let comments = h.queue.pendingMessages(chatID: "chat")
        XCTAssertEqual(comments.count, 1)
        XCTAssertNil(comments.first?.forwardRequest)
        XCTAssertEqual(comments.first?.body.message, "Reply to @[uid:2]")
        XCTAssertNil(comments.first?.body.replyToId)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "source").isEmpty)
    }

    func testForwardPickerServerReplacementConsentUpdatesPreviewWithoutSending() async throws {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(
            group: .init(id: "chat", myRole: .admin, kind: .group))
        let h = try await openDraftHarness(api: api)
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        h.store.rememberSendDecision(true, for: .init(chatID: "chat"))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", senderID: 2, at: 0)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        model.comment = "Keep this comment"
        let rejected = expectation(description: "Server asks for replacement consent")
        let idle = model.$isSubmitting.dropFirst().first(where: { !$0 })
            .sink { _ in rejected.fulfill() }
        var completions = 0
        let completed = expectation(description: "Replacement sent only after explicit Send")
        model.send {
            completions += 1
            completed.fulfill()
        }
        await api.waitForForwardRequests(1)
        await api.finishForwardRequest(
            0,
            with: .failure(
                APIError.http(
                    status: 400,
                    body: Data(
                        #"{"forwardPlaceholdersById":{"10":"pendingAudio","99":"nestedForward"}}"#
                            .utf8))))
        await fulfillment(of: [rejected], timeout: 5)
        idle.cancel()
        let confirmation = try XCTUnwrap(model.confirmation)
        XCTAssertTrue(confirmation.pendingAudio)
        XCTAssertFalse(confirmation.nestedForward)
        XCTAssertNil(model.previewMessage)
        XCTAssertTrue(model.submitBlocked)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(model.comment, "Keep this comment")
        XCTAssertNotNil(model.selectedTarget)
        model.confirm(confirmation)
        XCTAssertEqual(model.previewMessage?.messageType, .placeholder)
        XCTAssertEqual(model.previewMessage?.message, "pendingAudio")
        XCTAssertEqual(model.previewMessage?.sender.uid, 1)
        XCTAssertEqual(model.previewMessage?.forwardedFrom?.sender.uid, 2)
        XCTAssertFalse(model.submitBlocked)
        let beforeSend = await api.recordedForwardRequests()
        XCTAssertEqual(beforeSend.count, 1, "Continue must not submit")
        model.send {
            completions += 1
            completed.fulfill()
        }
        await api.waitForForwardRequests(2)
        let requests = await api.recordedForwardRequests()
        XCTAssertNotEqual(requests[0].clientGeneratedId, requests[1].clientGeneratedId)
        XCTAssertEqual(requests[1].messageIds, [source.id])
        XCTAssertEqual(requests[1].confirmedPlaceholders, ["10": "pendingAudio"])
        await api.finishForwardRequest(1, with: .success(.init(messageId: MessageID(20))))
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(
            h.queue.pendingMessages(chatID: "chat").map(\.body.message), ["Keep this comment"])
    }

    func testForwardPickerLocalReplacementConsentPrecedesPreviewAndKeepsBundleRepliesLocal()
        async throws
    {
        let h = try await openDraftHarness()
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", senderID: 2, at: 0)
        let nested = MessageResponse(
            id: source.id, chatId: source.chatId, clientGeneratedId: source.clientGeneratedId,
            messageType: .forwarded, sender: source.sender, createdAt: source.createdAt,
            isEdited: true, forwardedBundleId: "bundle",
            forwardedPreview: .init(total: 2, containsForwardedMessages: true, messages: []),
            forwardedThreadReplyCount: 8
        ).replacingThreadReplyCount(4)
        let reply = MessageResponse(
            id: MessageID(11), chatId: source.chatId, clientGeneratedId: "reply",
            messageType: .text, sender: source.sender, createdAt: source.createdAt,
            message: "Reply", replyToMessage: nested.replyPreview)
        let externalInvite = MessagePreview(
            id: MessageID(3), clientGeneratedId: "invite", createdAt: source.createdAt,
            sender: source.sender, messageType: .invite, message: "private invite code")
        let external = MessageResponse(
            id: MessageID(12), chatId: source.chatId, clientGeneratedId: "external",
            messageType: .text, sender: source.sender, createdAt: source.createdAt,
            isEdited: true, message: "External reply", replyToMessage: externalInvite,
            metadata: .init(linkPreviews: [
                .init(url: "https://example.com/ready", status: .ready),
                .init(url: "https://example.com/disabled", status: .disabled),
                .init(url: "https://example.com/pending", status: .pending),
            ])
        ).replacingThreadReplyCount(6)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [external, reply, nested], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        XCTAssertNil(model.previewMessage, "No misleading nested content before consent")
        XCTAssertTrue(model.previewRecords.isEmpty)
        let confirmation = try XCTUnwrap(model.confirmation)
        XCTAssertTrue(confirmation.nestedForward)
        model.confirm(confirmation)
        XCTAssertEqual(model.previewMessage?.messageType, .forwarded)
        XCTAssertEqual(model.previewMessage?.sender.uid, 1)
        XCTAssertEqual(
            model.previewRecords.map(\.id), [MessageID(10), MessageID(11), MessageID(12)])
        XCTAssertEqual(model.previewRecords[0].messageType, .placeholder)
        XCTAssertEqual(model.previewRecords[1].replyToMessage?.messageType, .placeholder)
        XCTAssertEqual(model.previewRecords[1].replyToMessage?.message, "nestedForward")
        XCTAssertEqual(model.previewRecords[2].replyToMessage?.messageType, .placeholder)
        XCTAssertEqual(model.previewRecords[2].replyToMessage?.message, "groupInvite")
        XCTAssertNil(model.previewRecords[0].forwardedBundleId)
        XCTAssertFalse(model.previewRecords[2].isEdited)
        XCTAssertEqual(model.previewRecords[0].forwardedThreadReplyCount, 8)
        XCTAssertEqual(model.previewRecords[2].forwardedThreadReplyCount, 6)
        XCTAssertTrue(model.previewRecords.allSatisfy { $0.threadInfo == nil })
        XCTAssertEqual(
            model.previewRecords[2].metadata?.linkPreviews.map(\.status), [.ready, .disabled])
        XCTAssertEqual(
            model.previewMessage?.forwardedPreview?.messages.map(\.forwardedThreadReplyCount),
            [8, nil, 6])
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        model.changeDestination()
        let single = ForwardDestinationPickerModel(
            store: h.store, sources: [nested], loadSources: nil)
        single.start()
        defer { single.stop() }
        try await chooseForwardDestination(.conversation(destination), in: single)
        XCTAssertEqual(single.previewMessage?.chatId, "source")
        XCTAssertEqual(single.previewMessage?.id, nested.id)
        XCTAssertEqual(single.previewMessage?.forwardedBundleId, "bundle")
        XCTAssertEqual(single.previewMessage?.sender.uid, 1)
        XCTAssertEqual(single.previewMessage?.forwardedThreadReplyCount, 8)
        XCTAssertNil(single.previewMessage?.threadInfo)
    }

    func testForwardPickerCommentStorageRetryDoesNotResendConfirmedForward() async throws {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(
            group: .init(id: "chat", myRole: .admin, kind: .group))
        let h = try await openDraftHarness(api: api)
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        h.store.rememberSendDecision(true, for: .init(chatID: "chat"))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", at: 0)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        model.comment = "Comment"
        h.probe.failEnqueue = true
        let failed = expectation(description: "Comment storage failure keeps confirmed submission")
        let idle = model.$isSubmitting.dropFirst().first(where: { !$0 })
            .sink { _ in failed.fulfill() }
        let completed = expectation(description: "Retry enqueues comment without forwarding again")
        model.send { completed.fulfill() }
        await api.waitForForwardRequests(1)
        await api.finishForwardRequest(0, with: .success(.init(messageId: MessageID(20))))
        await fulfillment(of: [failed], timeout: 5)
        idle.cancel()
        XCTAssertEqual(model.failure, .sendFailed)
        XCTAssertTrue(model.targetChangeBlocked)
        XCTAssertFalse(model.submitBlocked)
        h.probe.failEnqueue = false
        model.send { completed.fulfill() }
        await fulfillment(of: [completed], timeout: 5)
        let requests = await api.recordedForwardRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(h.queue.pendingMessages(chatID: "chat").map(\.body.message), ["Comment"])
    }

    func testForwardPickerSourceDeletionBlocksUnsentPreviewAndStopFencesLateReceipt() async throws {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(
            group: .init(id: "chat", myRole: .admin, kind: .group))
        let h = try await openDraftHarness(api: api)
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        h.store.rememberSendDecision(true, for: .init(chatID: "chat"))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", at: 0)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        h.store.conversationMessages.apply(.messageDeleted(source.redactedForDeletion()))
        XCTAssertEqual(model.failure, .stale)
        XCTAssertNil(model.previewMessage)
        XCTAssertTrue(model.submitBlocked)
        var completions = 0
        model.send { completions += 1 }
        let unsent = await api.recordedForwardRequests()
        XCTAssertTrue(unsent.isEmpty)
        let other = try TimelineTestFixtures.message(id: 11, chatID: "source", at: 0)
        let sending = ForwardDestinationPickerModel(
            store: h.store, sources: [other], loadSources: nil)
        sending.start()
        try await chooseForwardDestination(.conversation(destination), in: sending)
        sending.comment = "Must not leak after close"
        sending.send { completions += 1 }
        await api.waitForForwardRequests(1)
        sending.stop()
        await api.finishForwardRequest(0, with: .success(.init(messageId: MessageID(20))))
        XCTAssertEqual(completions, 0)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
    }

    func testForwardPickerRemotePendingAudioRequiresConsentBeforePreviewButSavingDoesNot()
        async throws
    {
        let h = try await openDraftHarness()
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let source = try TimelineTestFixtures.message(
            id: 10, chatID: "source", at: 0, type: .audio, fields: ["audioPending": true])
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        XCTAssertTrue(model.confirmation?.pendingAudio == true)
        XCTAssertNil(model.previewMessage)
        XCTAssertTrue(model.submitBlocked)
        model.confirm(try XCTUnwrap(model.confirmation))
        XCTAssertEqual(model.previewMessage?.messageType, .placeholder)
        XCTAssertEqual(model.previewMessage?.message, "pendingAudio")
        XCTAssertEqual(source.audioPending, true)
        XCTAssertEqual(source.messageType, .audio)
        model.changeDestination()
        try await chooseForwardDestination(.saved, in: model)
        XCTAssertNil(model.confirmation)
        XCTAssertEqual(model.previewMessage?.messageType, .audio)
        XCTAssertFalse(model.submitBlocked)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
    }

    func testForwardPickerDefiniteRejectionKeepsDestinationAndCommentAndAllowsChange() async throws
    {
        let api = FakeChatAPI()
        await api.setConversationPageMetadata(
            group: .init(id: "chat", myRole: .admin, kind: .group))
        let h = try await openDraftHarness(api: api)
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", at: 0)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        model.comment = "Keep this comment"
        let failed = expectation(description: "Definite rejection returns to editable preview")
        let idle = model.$isSubmitting.dropFirst().first(where: { !$0 })
            .sink { _ in failed.fulfill() }
        model.send { XCTFail("A rejected forward must not complete") }
        await api.waitForForwardRequests(1)
        await api.finishForwardRequest(
            0, with: .failure(APIError.http(status: 400, body: Data())))
        await fulfillment(of: [failed], timeout: 5)
        idle.cancel()
        XCTAssertEqual(model.failure, .sendFailed)
        XCTAssertNotNil(model.selectedTarget)
        XCTAssertNotNil(model.previewMessage)
        XCTAssertEqual(model.comment, "Keep this comment")
        XCTAssertFalse(model.targetChangeBlocked)
        XCTAssertFalse(model.commentBlocked)
        XCTAssertFalse(model.submitBlocked)
        model.changeDestination()
        XCTAssertNil(model.selectedTarget)
        XCTAssertEqual(model.comment, "Keep this comment")
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
    }

    func testForwardPickerExplicitSaveNeverTogglesAlreadySavedSourceOff() async throws {
        let api = FakeChatAPI()
        let h = try await openDraftHarness(api: api)
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        h.store.savedMessages.setAccount(1)
        let source = try TimelineTestFixtures.message(
            id: 1, senderID: 2, at: 1, text: "Captured text")
        let snapshotData = try JSONSerialization.data(withJSONObject: [
            "id": "saved-1", "originalMessageId": "1", "originalChatId": "chat",
            "originalSenderUid": 2, "originalCreatedAt": 0, "savedAt": 0,
            "messageType": "text", "message": "Captured text", "mentions": [], "attachments": [],
            "sender": try JSONSerialization.jsonObject(with: JSONEncoder().encode(source.sender)),
            "chat": ["id": "chat", "name": "Chat"], "canLocateContext": true,
        ])
        let snapshot = try JSONDecoder().decode(SavedMessageResponse.self, from: snapshotData)
        await api.setSaveResult(snapshot)
        try await h.store.savedMessages.save(source)
        let savedRevision = h.store.savedMessages.revision
        h.store.currentUserProfile = h.store.currentUserProfile?.withGroupChatWriteRestriction(true)
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.saved, in: model)
        XCTAssertEqual(h.store.savedMessages.revision, savedRevision)

        let completed = expectation(
            description: "Explicit save completes without removing snapshot")
        var completionCount = 0
        let onCompleted = {
            completionCount += 1
            completed.fulfill()
        }
        model.send(onCompleted: onCompleted)
        model.send(onCompleted: onCompleted)
        await fulfillment(of: [completed], timeout: 5)
        try await h.store.savedMessages.save(source)

        XCTAssertNil(model.failure)
        XCTAssertEqual(completionCount, 1)
        XCTAssertTrue(h.store.savedMessages.isSaved(chatID: source.chatId, messageID: source.id))
        XCTAssertEqual(h.store.savedMessages.items.map(\.id), [snapshot.id])
        XCTAssertEqual(h.store.savedMessages.items.first?.message, "Captured text")
        XCTAssertEqual(h.store.savedMessages.revision, savedRevision)
        XCTAssertTrue(h.queue.pendingMessages(chatID: source.chatId).isEmpty)
    }

    func testForwardPickerRejectsRestrictedGroupsAndThreadsButKeepsDMAndSavedChoices() async throws
    {
        let h = try await openDraftHarness()
        h.store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[],"groupChatWriteRestricted":true}"#
                    .utf8))
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", at: 0)
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        for kind in [ChatKind.group, .dm] {
            let chat = ConversationListItem.chat(
                .init(id: "destination", unreadCount: 0, archived: false, kind: kind))
            let thread = ConversationListItem.thread(
                .init(
                    chatId: "destination", chatName: "Destination",
                    threadRootMessage: source.replyPreview, replyCount: 1,
                    lastReplyAt: source.createdAt, unreadCount: 0, chatKind: kind,
                    subscribedAt: source.createdAt, archived: false))
            for destination in [chat, thread] {
                if kind == .group {
                    model.choose(.conversation(destination))
                    XCTAssertEqual(model.failure, .groupChatWriteRestricted)
                    XCTAssertNil(model.selectedTarget)
                    XCTAssertTrue(model.submitBlocked)
                } else {
                    try await chooseForwardDestination(.conversation(destination), in: model)
                    XCTAssertNil(model.destinationIssue)
                    XCTAssertFalse(model.submitBlocked)
                    model.changeDestination()
                }
            }
        }
        try await chooseForwardDestination(.saved, in: model)
        XCTAssertNil(model.destinationIssue)
        XCTAssertFalse(model.submitBlocked)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "destination").isEmpty)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "source").isEmpty)
    }

    func testForwardPickerLiveRestrictionOverridesOfflineSavedDecisionAndKeepsDraft() async throws {
        let h = try await openDraftHarness()
        let profile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        h.store.currentUserProfile = profile
        let source = try TimelineTestFixtures.message(id: 10, chatID: "source", at: 0)
        let destination = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let key = ConversationKey(chatID: "chat")
        h.store.rememberSendDecision(true, for: key)
        h.store.drafts.setDraftText("Keep this draft", chatID: "chat")
        h.store.drafts.setDraftReply(source.replyPreview, chatID: "chat")
        let observation = ChatDetailObservation(store: h.store, chatID: "chat", threadID: nil)
        let model = ForwardDestinationPickerModel(
            store: h.store, sources: [source], loadSources: nil)
        model.start()
        defer { model.stop() }
        try await chooseForwardDestination(.conversation(destination), in: model)
        h.store.setNetworkAuthorized(false)
        XCTAssertEqual(h.store.currentSavedSendDecision(for: key), true)
        XCTAssertFalse(model.submitBlocked)
        XCTAssertFalse(observation.groupChatWriteRestricted)

        h.store.currentUserProfile = profile.withGroupChatWriteRestriction(true)
        XCTAssertTrue(observation.groupChatWriteRestricted)
        XCTAssertEqual(
            model.destinationIssue,
            AppLanguage.localized("Your user group cannot post in group chats."))
        XCTAssertTrue(model.submitBlocked)
        var completed = false
        model.send { completed = true }
        XCTAssertFalse(completed)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "Keep this draft")
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), source.replyPreview)
        h.store.currentUserProfile = profile
        XCTAssertFalse(observation.groupChatWriteRestricted)
    }

    private func chooseForwardDestination(
        _ target: ForwardDestination, in model: ForwardDestinationPickerModel,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let resolved = expectation(description: "Forward destination resolves")
        let observation = model.$isResolving.dropFirst().first(where: { !$0 })
            .sink { _ in resolved.fulfill() }
        defer { observation.cancel() }
        model.choose(target)
        await fulfillment(of: [resolved], timeout: 5)
        XCTAssertNil(model.failure, file: file, line: line)
        XCTAssertNotNil(model.selectedTarget, file: file, line: line)
    }

    private func openDraftHarness(api: FakeChatAPI = FakeChatAPI()) async throws -> DraftHarness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ChatDraft-\(UUID().uuidString)")
        let localStore = try await Task.detached {
            try ChahuaLocalStore(directory: root, userID: 1)
        }.value
        let probe = DraftStorageProbe()
        let queue = OutgoingMessageQueue(
            apiClient: api,
            storage: AccountLocalStoreOwner(factory: { _ in localStore }),
            onInvalidToken: {},
            beforeStorageOperation: { operation in try await probe.check(operation) }
        )
        // These fixtures drive durable outbox transitions directly, independent of reachability.
        queue.setDispatchAuthorized(false)
        let store = ChatStore(apiClient: api, outgoingQueue: queue, onInvalidToken: {})
        addTeardownBlock {
            await MainActor.run { store.reset() }
            await queue.deactivate()
            try FileManager.default.removeItem(at: root)
        }
        await queue.activate(uid: 1)
        return DraftHarness(store: store, queue: queue, localStore: localStore, probe: probe)
    }

    private func waitForPersistedDraft(
        _ text: String, in harness: DraftHarness, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while harness.queue.snapshots[ConversationKey(chatID: "chat")]?.draft.text != text {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out awaiting persisted draft", file: file, line: line)
                throw DraftStorageProbe.Failure.timeout
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        let persisted = try await harness.localStore.load()
        XCTAssertEqual(
            persisted.first { $0.chatID == "chat" }?.draft.text, text, file: file, line: line)
    }

    private func restoreInterruptedSend(in h: DraftHarness) async throws -> PendingOutgoingMessage {
        h.store.drafts.setDraftText("original submitted text", chatID: "chat")
        let submitted = await h.store.drafts.submitDraft(chatID: "chat")
        XCTAssertTrue(submitted)
        let item = try XCTUnwrap(h.queue.pendingMessages(chatID: "chat").first)
        let claim = try await h.localStore.claimNext(
            chatID: "chat", threadID: nil, expectedID: item.clientGeneratedID, retryCreate: false)
        let sending = try XCTUnwrap(claim.message)
        XCTAssertEqual(sending.clientGeneratedID, item.clientGeneratedID)
        XCTAssertEqual(sending.state, .sending)
        await h.queue.deactivate()
        h.store.reset()
        await h.queue.activate(uid: 1)
        let pending = try XCTUnwrap(h.store.conversationMessages.pending(chatID: "chat").first)
        XCTAssertEqual(pending.clientGeneratedID, item.clientGeneratedID)
        if case .failed(let failure, _) = pending.phase {
            XCTAssertEqual(failure.stage, .create)
            XCTAssertEqual(failure.reason, .unknownOutcome)
        } else {
            XCTFail("An interrupted send must restore as a failed create")
        }
        XCTAssertFalse(pending.canEdit)
        return pending
    }

    func testRealtimeDeliveryAdoptsServerCopyWithoutConsumingNewDraft() async throws {
        let api = FakeChatAPI(chatResults: [
            .success(.init(chats: [.init(id: "chat", unreadCount: 0, archived: false, kind: .dm)]))
        ])
        let h = try await openDraftHarness(api: api)
        let pending = try await restoreInterruptedSend(in: h)
        await h.store.loadActiveChats()
        h.store.drafts.setDraftText("new draft", chatID: "chat")
        let reply = try TimelineTestFixtures.message(id: 4, senderID: 2, at: 4).replyPreview
        h.store.drafts.setDraftReply(reply, chatID: "chat")

        let unrelated = try TimelineTestFixtures.message(
            id: 10, senderID: 2, at: 10, text: "another sender",
            clientGeneratedID: pending.clientGeneratedID)
        await h.store.applyRealtimeEvent(.message(unrelated), currentUserID: 1)
        XCTAssertEqual(h.store.conversationMessages.pending(chatID: "chat"), [pending])
        XCTAssertEqual(h.store.state.chats.first?.lastMessage?.id, unrelated.id)

        let remote = try TimelineTestFixtures.message(
            id: 11, at: 11, text: "server copy", clientGeneratedID: pending.clientGeneratedID)
        await h.store.applyRealtimeEvent(.message(remote), currentUserID: 1)
        await h.store.applyRealtimeEvent(
            .message(remote.replacingMessageText("late duplicate POST content")), currentUserID: 1)
        XCTAssertTrue(h.store.conversationMessages.pending(chatID: "chat").isEmpty)
        XCTAssertNil(h.store.pendingListPreviews[ConversationKey(chatID: "chat")])
        XCTAssertEqual(h.store.state.chats.first?.lastMessage?.message, "server copy")
        XCTAssertEqual(h.store.drafts.draftText(chatID: "chat"), "new draft")
        XCTAssertEqual(h.store.drafts.draftReply(chatID: "chat"), reply)
    }

    func testRemovingLocalFailureDoesNotSuppressLaterServerPublication() async throws {
        let api = FakeChatAPI(chatResults: [
            .success(.init(chats: [.init(id: "chat", unreadCount: 0, archived: false, kind: .dm)]))
        ])
        let h = try await openDraftHarness(api: api)
        let pending = try await restoreInterruptedSend(in: h)
        await h.store.loadActiveChats()
        try await h.queue.removeOutgoing(
            chatID: "chat", itemID: pending.clientGeneratedID, allowPossibleDelivery: true)
        XCTAssertTrue(h.store.conversationMessages.pending(chatID: "chat").isEmpty)
        XCTAssertNil(h.store.pendingListPreviews[ConversationKey(chatID: "chat")])

        let remote = try TimelineTestFixtures.message(
            id: 11, at: 11, text: "late server copy", clientGeneratedID: pending.clientGeneratedID)
        await h.store.applyRealtimeEvent(.message(remote), currentUserID: 1)
        XCTAssertEqual(h.store.state.chats.first?.lastMessage?.message, "late server copy")
        XCTAssertEqual(h.store.state.chats.first?.lastMessage?.isDeleted, false)
        await api.appendMessageResult(chatID: "chat", page: .init(messages: [remote]))
        let page = try await h.store.fetchMessages(chatID: "chat").response
        XCTAssertEqual(page.messages, [remote])
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
    }

    func testHistoryIngressSettlesAndRedactsDeletedReceiptBeforeReturningSnapshot() async throws {
        let api = FakeChatAPI()
        let h = try await openDraftHarness(api: api)
        let pending = try await restoreInterruptedSend(in: h)
        let remote = try TimelineTestFixtures.message(
            id: 1, at: 1, text: "private body", isDeleted: true,
            clientGeneratedID: pending.clientGeneratedID)
        await api.appendMessageResult(chatID: "chat", page: try TimelineTestFixtures.page([remote]))
        let page = try await h.store.fetchMessages(chatID: "chat").response
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
        XCTAssertEqual(page.messages.map(\.clientGeneratedId), [pending.clientGeneratedID])
        XCTAssertEqual(page.messages.first?.isDeleted, true)
        XCTAssertNil(page.messages.first?.message)
        XCTAssertTrue(h.store.conversationMessages.pending(chatID: "chat").isEmpty)
        await h.queue.deactivate()
        h.store.reset()
        await h.queue.activate(uid: 1)
        XCTAssertTrue(h.queue.pendingMessages(chatID: "chat").isEmpty)
    }

    func testThreadPaginationDeduplicatesAndRejectsRepeatedCursorWithoutRemovingRows() async throws
    {
        let first = try ScopeTestFixtures.thread(id: 1)
        let second = try ScopeTestFixtures.thread(id: 2)
        let rejected = try ScopeTestFixtures.thread(id: 3)
        let api = FakeChatAPI(threadResults: [
            .success(.init(threads: [first], nextCursor: "next")),
            .success(.init(threads: [first, second])),
            .success(.init(threads: [second], nextCursor: "loop")),
            .success(.init(threads: [rejected], nextCursor: "loop")),
        ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        await store.loadActiveThreads()
        XCTAssertEqual(store.state.threads, [first, second])
        await store.refreshActiveThreads()
        // The first refresh page was accepted; the malformed second page neither
        // contributes a row nor removes the retained tail.
        XCTAssertEqual(store.state.threads, [second, first])
        XCTAssertEqual(store.state.threadListLoadPhase, .loaded)
        XCTAssertTrue(store.state.threadListRefreshFailed)
    }

    func testChatsOnlyRefreshDoesNotDiscardPendingRealtimeMembershipRefresh() async throws {
        let first = try ScopeTestFixtures.thread(id: 1)
        let archived = try ScopeTestFixtures.thread(id: 1, archived: true)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [])), .success(.init(chats: []))],
            threadResults: [.success(.init(threads: [first])), .success(.init(threads: []))],
            archivedThreadResults: [.success(.init(threads: [archived]))])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.cancelRealtimeRecovery() }
        await store.loadActiveThreads()
        await store.applyRealtimeEvent(
            .threadMembershipChanged(
                .init(
                    threadRootId: "1", chatId: "chat")), currentUserID: 1)
        await store.refreshActiveChats()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.state.archivedThreads != [archived] || !store.state.threads.isEmpty {
            guard ContinuousClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.state.archivedThreads, [archived])
        XCTAssertTrue(store.state.threads.isEmpty)
        let queries = await api.recordedThreadQueries()
        XCTAssertEqual(queries.count, 3)
        XCTAssertEqual(queries.dropFirst().map(\.rootId), [MessageID(1), MessageID(1)])
        XCTAssertEqual(queries.dropFirst().map(\.archived), [false, true])
    }

    func testThreadSubscriptionChangesMoveListsOnlyAfterServerAcceptance() async throws {
        let root = try ScopeTestFixtures.thread(chatID: "chat", id: 1).threadRootMessage
        let peer = MemberSummary(uid: 2, username: "Grace", gender: 1)
        let thread = ThreadListItem(
            chatId: "chat", chatName: "Grace", threadRootMessage: root, peer: peer,
            replyCount: 1, lastReplyAt: root.createdAt, unreadCount: 0,
            subscribedAt: root.createdAt, archived: false)
        let api = FakeChatAPI(
            threadResults: [.success(.init(threads: [thread]))],
            archiveResults: [.success(()), .failure(FakeChatAPIError.failed), .success(())])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.cancelRealtimeRecovery() }
        await store.loadActiveThreads()

        let muted = try await store.changeThreadSubscription(
            .mute(true), chatID: "chat", threadID: "1")
        XCTAssertEqual(muted, .init(subscribed: true, archived: false, muted: true))
        XCTAssertTrue(store.state.archivedThreads.isEmpty)
        XCTAssertEqual(store.state.threads.first?.isMuted, true)
        let archived = try await store.changeThreadSubscription(
            .archive, chatID: "chat", threadID: "1")
        XCTAssertEqual(
            archived, ThreadSubscriptionStatus(subscribed: true, archived: true, muted: true))
        XCTAssertTrue(store.state.threads.isEmpty)
        XCTAssertEqual(store.state.archivedThreads, [thread.withArchived(true, muted: true)])
        XCTAssertEqual(store.state.archivedThreads.first?.peer, peer)

        do {
            _ = try await store.changeThreadSubscription(
                .unarchive, chatID: "chat", threadID: "1")
            XCTFail("A rejected unarchive must surface its failure")
        } catch {
            XCTAssertTrue(store.state.threads.isEmpty)
            XCTAssertEqual(store.state.archivedThreads, [thread.withArchived(true, muted: true)])
        }

        let restored = try await store.changeThreadSubscription(
            .unarchive, chatID: "chat", threadID: "1")
        XCTAssertEqual(
            restored, ThreadSubscriptionStatus(subscribed: true, archived: false, muted: true))
        XCTAssertEqual(store.state.threads, [thread.withArchived(false, muted: true)])
        await store.applyRealtimeEvent(
            .threadMembershipChanged(
                .init(
                    threadRootId: "1", chatId: "chat",
                    status: .init(subscribed: true, archived: false, muted: false))),
            currentUserID: 1)
        XCTAssertEqual(store.state.threads.first?.isMuted, false)
        XCTAssertTrue(store.state.archivedThreads.isEmpty)
    }

    func testAccountBadgePreferencePatchesPreserveMembershipAndHandleFailure() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[],"showMembershipMessages":true,"showUnreadMessageCount":false}"#
                    .utf8))
        XCTAssertEqual(store.currentUserProfile?.showUnreadMessageCount, false)
        _ = try await store.updateChatSettings(showUnreadMessageCount: true)
        XCTAssertEqual(store.currentUserProfile?.showMembershipMessages, true)
        XCTAssertEqual(store.currentUserProfile?.showUnreadMessageCount, true)
        _ = try await store.updateChatSettings(showMembershipMessages: false)
        XCTAssertEqual(store.currentUserProfile?.showMembershipMessages, false)
        XCTAssertEqual(store.currentUserProfile?.showUnreadMessageCount, true)
        let bodies = await api.chatSettingsBodies
        XCTAssertEqual(
            bodies,
            [.init(showUnreadMessageCount: true), .init(showMembershipMessages: false)])

        await api.setChatSettingsFailure(true)
        do {
            _ = try await store.updateChatSettings(showUnreadMessageCount: false)
            XCTFail("Failed saves must not publish an unconfirmed preference.")
        } catch {}
        XCTAssertEqual(store.currentUserProfile?.showUnreadMessageCount, true)
        XCTAssertEqual(store.currentUserProfile?.showMembershipMessages, false)
        await api.setChatSettingsFailure(false)
        _ = try await store.updateChatSettings(showUnreadMessageCount: false)
        XCTAssertEqual(store.currentUserProfile?.showUnreadMessageCount, false)
        await store.applyRealtimeEvent(
            .chatSettingsChanged(.init(showMembershipMessages: true, showUnreadMessageCount: true)),
            currentUserID: 1)
        XCTAssertEqual(store.currentUserProfile?.showMembershipMessages, true)
        XCTAssertEqual(store.currentUserProfile?.showUnreadMessageCount, true)
    }

    func testBackBadgeUsesSnapshotModeAndExcludesParentBeforeMessageCap() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[],"showMembershipMessages":true,"showUnreadMessageCount":false}"#
                    .utf8))
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 7)
        let chats: [MainUnreadSnapshot.Chat] = [
            .init(chatId: "current", unreadCount: 1000),
            .init(chatId: "other", unreadCount: 600),
            .init(chatId: "unloaded", unreadCount: 300),
        ]
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [], appBadgeCount: 1000,
                    mainUnread: .init(showUnreadMessageCount: true, chats: chats))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 900)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "other"), 1000)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "archived"), 1000)
        XCTAssertEqual(store.state.unreadBadgeCount(), 1000)
        var invalidations = 0
        let observation = store.conversationWatchInvalidations.sink { invalidations += 1 }
        defer { observation.cancel() }
        await store.applyRealtimeEvent(
            .chatSettingsChanged(.init(showMembershipMessages: true, showUnreadMessageCount: true)),
            currentUserID: 1)
        XCTAssertEqual(invalidations, 0, "Count-only settings must not reset loaded conversations.")
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 900)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false, summaries: [], appBadgeCount: 3,
                    mainUnread: .init(showUnreadMessageCount: false, chats: chats))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 2)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "archived"), 3)
        XCTAssertEqual(store.state.unreadBadgeCount(), 3)
        XCTAssertEqual(store.currentUserProfile?.showUnreadMessageCount, true)
    }

    func testBackBadgeUsesAuthoritativeSnapshotRatherThanMessagesOrLoadedRows() async throws {
        let api = FakeChatAPI(
            chatResults: [
                .success(
                    .init(chats: [
                        .init(id: "current", unreadCount: 5, archived: false, kind: .group),
                        .init(id: "other", unreadCount: 2, archived: false, kind: .dm),
                        .init(
                            id: "muted", unreadCount: 58, muteOverride: true, isMuted: true,
                            archived: false, kind: .group),
                    ]))
            ],
            archivedChatResults: [
                .success(
                    .init(chats: [
                        .init(id: "archived", unreadCount: 30, archived: true, kind: .group)
                    ]))
            ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        await store.loadArchivedChats()
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 7)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [], appBadgeCount: 100,
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [
                            .init(chatId: "current", unreadCount: 5),
                            .init(chatId: "other", unreadCount: 2),
                            .init(chatId: "unloaded", unreadCount: 93),
                        ]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 2)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "other"), 2)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "unloaded"), 2)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "muted"), 3)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "archived"), 3)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "read"), 3)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: nil), 0)
        XCTAssertEqual(store.state.appBadgeCount, 100)
        XCTAssertTrue(store.state.conversationUnreadSummaries.isEmpty)
    }

    func testBackBadgePartialSnapshotsReplaceMembershipAndOmissionRetainsIt() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 7)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [], appBadgeCount: 100,
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [
                            .init(chatId: "current", unreadCount: 5),
                            .init(chatId: "other", unreadCount: 95),
                        ]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(requestId: 7, full: false, summaries: [], appBadgeCount: 101)),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [
                            .init(chatId: "other", unreadCount: 95),
                            .init(chatId: "third", unreadCount: 6),
                        ]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 2)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "third"), 1)
        XCTAssertEqual(store.state.appBadgeCount, 101)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false, summaries: [],
                    mainUnread: .init(showUnreadMessageCount: false, chats: []))),
            currentUserID: 1)
        XCTAssertEqual(store.state.mainUnread?.chats, [])
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 95)]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        await store.applyRealtimeEvent(
            .conversationUnread(.init(requestId: 7, full: true, summaries: [])),
            currentUserID: 1)
        XCTAssertNil(store.state.mainUnread)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 95)]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [],
                    mainUnread: .init(showUnreadMessageCount: false, chats: []))),
            currentUserID: 1)
        XCTAssertEqual(store.state.mainUnread?.chats, [])
    }

    func testBackBadgeLocalMessagesAndReadsWaitForAuthoritativeSnapshot() async throws {
        let api = FakeChatAPI(
            chatResults: [
                .success(
                    .init(chats: [
                        .init(id: "current", unreadCount: 5, archived: false, kind: .group),
                        .init(id: "other", unreadCount: 2, archived: false, kind: .dm),
                    ]))
            ],
            readResults: [
                .success(.init(lastReadMessageId: MessageID(20), unreadCount: 0)),
                .success(.init(lastReadMessageId: MessageID(20), unreadCount: 0)),
            ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 7)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [], appBadgeCount: 100,
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [
                            .init(chatId: "current", unreadCount: 5),
                            .init(chatId: "other", unreadCount: 2),
                            .init(chatId: "unloaded", unreadCount: 93),
                        ]))),
            currentUserID: 1)
        for (index, chatID) in ["current", "other"].enumerated() {
            let message = try TimelineTestFixtures.message(
                id: UInt64(index + 10), chatID: chatID, senderID: 2, at: index + 10)
            await store.applyRealtimeEvent(.message(message), currentUserID: 1)
            await store.applyRealtimeEvent(.message(message), currentUserID: 1)
            XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 2)
            try await store.markRead(chatID: chatID, threadID: nil, messageID: MessageID(20))
            XCTAssertEqual(store.state.chats.first { $0.id == chatID }?.unreadCount, 0)
            XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 2)
        }
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(requestId: 7, full: false, summaries: [], appBadgeCount: 95)),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 2)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "unloaded", unreadCount: 95)]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        XCTAssertEqual(store.state.appBadgeCount, 95)
    }

    func testBackBadgeRoutesAndWindowsShareSnapshotWithoutRegisteringWatches() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        var invalidations = 0
        let observation = store.conversationWatchInvalidations.sink { invalidations += 1 }
        defer { observation.cancel() }
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 7)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [
                            .init(chatId: "current", unreadCount: 5),
                            .init(chatId: "unloaded", unreadCount: 95),
                        ]))),
            currentUserID: 1)
        XCTAssertTrue(store.state.chats.isEmpty)
        // Main → Archive → Chat, threads, searches, and notification routes use the parent chat ID.
        for chatID in ["current", "unloaded", "current"] {
            XCTAssertEqual(store.backBadgeCount(excludingChatID: chatID), 1)
        }
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "read"), 2)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: nil), 0)
        XCTAssertEqual(invalidations, 0)
        XCTAssertTrue(store.conversationStateScope.isEmpty)
        store.reset()
        XCTAssertNil(store.state.mainUnread)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
    }

    func testBackBadgeDisconnectAndReplacementWatchRequireMatchingFullFrame() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 7)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 5)]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 5)]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        store.setRealtimeStatus(.reconnecting)
        XCTAssertNil(store.state.mainUnread)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 5)]))),
            currentUserID: 1)
        XCTAssertNil(store.state.mainUnread)
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 8)
        for (requestID, full) in [(UInt32(7), true), (UInt32(8), false)] {
            await store.applyRealtimeEvent(
                .conversationUnread(
                    .init(
                        requestId: requestID, full: full, summaries: [],
                        mainUnread: .init(
                            showUnreadMessageCount: false,
                            chats: [.init(chatId: "other", unreadCount: 5)]))),
                currentUserID: 1)
            XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
        }
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 8, full: true, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 5)]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        store.beginConversationUnreadWatch(requestID: 9)
        // Retain the last accepted snapshot while a replacement watch awaits its full frame.
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        for (requestID, full) in [(UInt32(8), true), (UInt32(9), false)] {
            await store.applyRealtimeEvent(
                .conversationUnread(
                    .init(
                        requestId: requestID, full: full, summaries: [],
                        mainUnread: .init(showUnreadMessageCount: false, chats: []))),
                currentUserID: 1)
            XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        }
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 9, full: true, summaries: [],
                    mainUnread: .init(showUnreadMessageCount: false, chats: []))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
    }

    func testBackBadgeWatchErrorAndClearHideSnapshotUntilNewFullSnapshot() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 7)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 5)]))),
            currentUserID: 1)
        await store.applyRealtimeEvent(
            .conversationUnreadError(.init(requestId: 6)), currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        await store.applyRealtimeEvent(
            .conversationUnreadError(.init(requestId: 7)), currentUserID: 1)
        XCTAssertNil(store.state.mainUnread)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 5)]))),
            currentUserID: 1)
        XCTAssertNil(store.state.mainUnread)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 5)]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 1)
        store.clearConversationWatches()
        XCTAssertNil(store.state.mainUnread)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [],
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 5)]))),
            currentUserID: 1)
        XCTAssertEqual(store.backBadgeCount(excludingChatID: "current"), 0)
    }

    func testUnreadWatchRequiresFullSnapshotAndUsesServerAppBadge() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        func summary(_ key: String, _ count: Int64) -> ConversationUnreadSummary {
            .init(
                key: key, unreadAttentionCount: 0, unreadConversationCount: count,
                unreadMessageCount: count, unreadUnmutedAttentionCount: 0,
                unreadUnmutedConversationCount: count, unreadUnmutedMessageCount: count)
        }
        store.setRealtimeStatus(.connected)
        store.beginConversationUnreadWatch(requestID: 7)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(requestId: 7, full: false, summaries: [summary("groups", 9)])),
            currentUserID: 1)
        XCTAssertTrue(store.state.conversationUnreadSummaries.isEmpty)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: true, summaries: [summary("groups", 2), summary("dms", 3)],
                    appBadgeCount: 42)), currentUserID: 1)
        XCTAssertEqual(store.state.unreadBadgeCount(), 42, "The badge is not a loaded-list sum")
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(requestId: 7, full: false, summaries: [summary("groups", 0)])),
            currentUserID: 1)
        XCTAssertEqual(
            store.state.conversationUnreadSummaries.first { $0.key == "groups" }?
                .unreadMessageCount, 0)
        XCTAssertEqual(
            store.state.conversationUnreadSummaries.first { $0.key == "dms" }?.unreadMessageCount, 3
        )
        XCTAssertEqual(store.state.appBadgeCount, 42)
        store.beginConversationUnreadWatch(requestID: 8)
        await store.applyRealtimeEvent(
            .conversationUnread(.init(requestId: 7, full: true, summaries: [], appBadgeCount: 99)),
            currentUserID: 1)
        XCTAssertEqual(store.state.appBadgeCount, 42)
        await store.applyRealtimeEvent(
            .conversationUnread(.init(requestId: 8, full: true, summaries: [summary("groups", 1)])),
            currentUserID: 1)
        XCTAssertEqual(store.state.conversationUnreadSummaries.map(\.key), ["groups"])
        XCTAssertNil(store.state.appBadgeCount, "A full snapshot replaces optional badge state")
        store.setRealtimeStatus(.reconnecting)
        await store.applyRealtimeEvent(
            .conversationUnread(.init(requestId: 8, full: true, summaries: [], appBadgeCount: 99)),
            currentUserID: 1)
        XCTAssertNil(store.state.appBadgeCount)
    }

    func testMarkReadSkipsKnownCursorAndKeepsConversationScopesIndependent() async throws {
        let chat = ChatListItem(
            id: "chat", unreadCount: 0, lastReadMessageId: MessageID(9), archived: false,
            kind: .group)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [chat]))],
            readResults: Array(
                repeating: .success(.init(lastReadMessageId: MessageID(9), unreadCount: 0)),
                count: 8))
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()

        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(4))
        try await store.markRead(chatID: "chat", threadID: "1", messageID: MessageID(4))
        try await store.markRead(chatID: "chat", threadID: "1", messageID: MessageID(4))
        try await store.markRead(chatID: "chat", threadID: "1", messageID: MessageID(1))
        try await store.markRead(chatID: "chat", threadID: "1", messageID: MessageID(2))
        try await store.markRead(chatID: "other", threadID: nil, messageID: MessageID(4))
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(10))

        let requests = await api.recordedReadRequests()
        XCTAssertEqual(requests, ["chat:1:4", "other::4", "chat::10"])
    }

    func testMarkReadRetainsWatchesAndUnrelatedStateAndSummaryUpdates() async throws {
        let api = FakeChatAPI(
            chatResults: [
                .success(
                    .init(chats: [
                        .init(id: "chat", unreadCount: 8, archived: false, kind: .group),
                        .init(id: "other", unreadCount: 8, archived: false, kind: .group),
                    ]))
            ],
            readResults: [.success(.init(lastReadMessageId: MessageID(9), unreadCount: 0))])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        store.setRealtimeStatus(.connected)
        store.setConversationStateScope(
            [.init(chatId: "chat"), .init(chatId: "other")], for: UUID())
        store.beginConversationStatesWatch(requestID: 5)
        store.beginConversationUnreadWatch(requestID: 7)
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: true,
                    states: [
                        .init(
                            chatId: "chat", accessible: true, lastReadMessageId: MessageID(1),
                            unreadCount: 8, unreadMentions: 0, unreadReactions: 0),
                        .init(
                            chatId: "other", accessible: true, lastReadMessageId: MessageID(1),
                            unreadCount: 8, unreadMentions: 0, unreadReactions: 0),
                    ])), currentUserID: 1)
        await store.applyRealtimeEvent(
            .conversationUnread(.init(requestId: 7, full: true, summaries: [], appBadgeCount: 16)),
            currentUserID: 1)
        var invalidations = 0
        let observation = store.conversationWatchInvalidations.sink { invalidations += 1 }
        defer { observation.cancel() }

        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: true,
                    states: [
                        .init(
                            chatId: "chat", accessible: true, lastReadMessageId: MessageID(9),
                            unreadCount: 0, unreadMentions: 0, unreadReactions: 0),
                        .init(
                            chatId: "other", accessible: true, lastReadMessageId: MessageID(5),
                            unreadCount: 4, unreadMentions: 1, unreadReactions: 2),
                    ])), currentUserID: 1)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: 7, full: false,
                    summaries: [
                        .init(
                            key: "groups", unreadAttentionCount: 1, unreadConversationCount: 1,
                            unreadMessageCount: 4, unreadUnmutedAttentionCount: 1,
                            unreadUnmutedConversationCount: 1, unreadUnmutedMessageCount: 4)
                    ], appBadgeCount: 4)), currentUserID: 1)

        XCTAssertEqual(invalidations, 0)
        XCTAssertTrue(store.conversationStateReady(chatID: "chat", threadID: nil))
        XCTAssertTrue(store.conversationStateReady(chatID: "other", threadID: nil))
        XCTAssertEqual(store.state.chats.first { $0.id == "chat" }?.lastReadMessageId, MessageID(9))
        XCTAssertEqual(store.state.chats.first { $0.id == "chat" }?.unreadCount, 0)
        XCTAssertEqual(store.state.chats.first { $0.id == "other" }?.unreadCount, 4)
        XCTAssertEqual(store.state.chats.first { $0.id == "other" }?.unreadReactions, 2)
        XCTAssertEqual(store.state.appBadgeCount, 4)
        XCTAssertEqual(store.state.conversationUnreadSummaries.first?.unreadMessageCount, 4)
        try await Task.sleep(for: .milliseconds(150))
        let stateRequests = await api.recordedStateRequests()
        XCTAssertTrue(
            stateRequests.isEmpty, "Healthy scopes must not fall back to HTTP after a read")
    }

    func testWebSocketReadAckBeforeHTTPResponseAllowsLaterUnreadRewind() async throws {
        let api = FakeChatAPI(
            chatResults: [
                .success(
                    .init(chats: [
                        .init(id: "chat", unreadCount: 8, archived: false, kind: .group)
                    ]))
            ])
        await api.suspendNextReadRequest()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        store.setRealtimeStatus(.connected)
        store.setConversationStateScope([.init(chatId: "chat")], for: UUID())
        store.beginConversationStatesWatch(requestID: 5)
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: true,
                    states: [
                        .init(
                            chatId: "chat", accessible: true, lastReadMessageId: MessageID(1),
                            unreadCount: 8, unreadMentions: 0, unreadReactions: 0)
                    ])), currentUserID: 1)

        let reading = Task {
            try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        }
        await api.waitForReadRequest()
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: false,
                    states: [
                        .init(
                            chatId: "chat", accessible: true, lastReadMessageId: MessageID(9),
                            unreadCount: 0, unreadMentions: 0, unreadReactions: 0)
                    ])), currentUserID: 1)
        XCTAssertEqual(store.state.chats.first?.lastReadMessageId, MessageID(9))
        await api.resumeReadRequest(
            with: .success(.init(lastReadMessageId: MessageID(9), unreadCount: 0)))
        try await reading.value
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: false,
                    states: [
                        .init(
                            chatId: "chat", accessible: true, lastReadMessageId: nil,
                            unreadCount: 1, unreadMentions: 0, unreadReactions: 0)
                    ])), currentUserID: 1)
        XCTAssertNil(store.state.chats.first?.lastReadMessageId)
        XCTAssertEqual(store.state.chats.first?.unreadCount, 1)
        XCTAssertTrue(store.conversationStateReady(chatID: "chat", threadID: nil))
    }

    func testAmbiguousLowerWatchedCursorReconcilesOnlyItsScopeAndAllowsCoalescedUnread()
        async throws
    {
        let api = FakeChatAPI(
            chatResults: [
                .success(
                    .init(chats: [
                        .init(id: "chat", unreadCount: 8, archived: false, kind: .group),
                        .init(id: "other", unreadCount: 8, archived: false, kind: .group),
                    ]))
            ],
            readResults: [
                .success(.init(lastReadMessageId: MessageID(10), unreadCount: 0)),
                .success(.init(lastReadMessageId: MessageID(11), unreadCount: 0)),
            ], suspendStateRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        store.setRealtimeStatus(.connected)
        store.setConversationStateScope(
            [.init(chatId: "chat"), .init(chatId: "other")], for: UUID())
        store.beginConversationStatesWatch(requestID: 5)
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: true,
                    states: [
                        .init(
                            chatId: "chat", accessible: true, lastReadMessageId: MessageID(1),
                            unreadCount: 8, unreadMentions: 0, unreadReactions: 0),
                        .init(
                            chatId: "other", accessible: true, lastReadMessageId: MessageID(1),
                            unreadCount: 8, unreadMentions: 0, unreadReactions: 0),
                    ])), currentUserID: 1)
        var invalidations = 0
        let observation = store.conversationWatchInvalidations.sink { invalidations += 1 }
        defer { observation.cancel() }
        await api.suspendNextReadRequest()
        let reading = Task {
            try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        }
        await api.waitForReadRequest()
        let lower = ConversationState(
            chatId: "chat", accessible: true, lastReadMessageId: MessageID(2),
            unreadCount: 7, unreadMentions: 0, unreadReactions: 0)
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: false,
                    states: [
                        lower,
                        .init(
                            chatId: "other", accessible: true, lastReadMessageId: MessageID(5),
                            unreadCount: 4, unreadMentions: 0, unreadReactions: 0),
                    ])), currentUserID: 1)
        await api.resumeReadRequest(
            with: .success(.init(lastReadMessageId: MessageID(9), unreadCount: 0)))
        try await reading.value
        await api.waitForStateRequest()
        for _ in 0..<3 {
            await store.applyRealtimeEvent(
                .conversationStates(.init(requestId: 5, full: false, states: [lower])),
                currentUserID: 1)
        }
        XCTAssertEqual(store.state.chats.first { $0.id == "chat" }?.lastReadMessageId, MessageID(9))
        XCTAssertEqual(store.state.chats.first { $0.id == "other" }?.unreadCount, 4)
        XCTAssertTrue(store.conversationStateReady(chatID: "chat", threadID: nil))
        await api.resumeStateRequest(
            with: .init(lastReadMessageId: MessageID(9), unreadCount: 0, unreadReactions: 3))
        let staleDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.state.chats.first(where: { $0.id == "chat" })?.unreadReactions != 3,
            ContinuousClock.now < staleDeadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.state.chats.first { $0.id == "chat" }?.unreadReactions, 3)

        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(10))
        // The server coalesced read(10) and mark-unread; no >=10 WS ack exists.
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: false,
                    states: [
                        .init(
                            chatId: "chat", accessible: true, lastReadMessageId: nil,
                            unreadCount: 1, unreadMentions: 0, unreadReactions: 0)
                    ])), currentUserID: 1)
        await api.waitForStateRequest()
        XCTAssertEqual(
            store.state.chats.first { $0.id == "chat" }?.lastReadMessageId, MessageID(10))
        await api.resumeStateRequest(with: .init(lastReadMessageId: nil, unreadCount: 1))
        let rewindDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.state.chats.first(where: { $0.id == "chat" })?.lastReadMessageId != nil,
            ContinuousClock.now < rewindDeadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(store.state.chats.first { $0.id == "chat" }?.lastReadMessageId)
        XCTAssertEqual(store.state.chats.first { $0.id == "chat" }?.unreadCount, 1)
        XCTAssertTrue(store.conversationStateReady(chatID: "other", threadID: nil))
        XCTAssertEqual(invalidations, 0)
        let requests = await api.recordedStateRequests()
        XCTAssertEqual(requests, ["chat:", "chat:"], "Ambiguity is scoped and coalesced")

        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(11))
        await store.applyRealtimeEvent(
            .conversationStates(.init(requestId: 5, full: false, states: [lower])),
            currentUserID: 1)
        await api.waitForStateRequest()
        await api.failStateRequest(APIError.unavailable)
        try await Task.sleep(for: .milliseconds(150))
        let cached = try await store.conversationReadState(chatID: "chat", threadID: nil)
        XCTAssertEqual(cached.lastReadMessageId, MessageID(11))
        XCTAssertTrue(store.conversationStateReady(chatID: "chat", threadID: nil))
        let afterFailure = await api.recordedStateRequests()
        XCTAssertEqual(
            afterFailure, ["chat:", "chat:", "chat:"], "A failed reconciliation cannot spin")
    }

    func testReadFailureDoesNotSuppressRetryAndResetClearsKnownCursor() async throws {
        let api = FakeChatAPI(readResults: [
            .failure(APIError.unavailable),
            .success(.init(lastReadMessageId: MessageID(9), unreadCount: 0)),
            .success(.init(lastReadMessageId: MessageID(9), unreadCount: 0)),
        ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        do {
            try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
            XCTFail("A failed request must be reported")
        } catch APIError.unavailable {
        }
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(8))
        store.reset()
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        let requests = await api.recordedReadRequests()
        XCTAssertEqual(requests, ["chat::9", "chat::9", "chat::9"])
    }

    func testResetFencesDelayedReadFailureFromPreviousAccount() async throws {
        let api = FakeChatAPI(readResults: [
            .success(.init(lastReadMessageId: MessageID(9), unreadCount: 0))
        ])
        await api.suspendNextReadRequest()
        var invalidTokenCalls = 0
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api),
            onInvalidToken: { invalidTokenCalls += 1 })
        defer { store.reset() }
        let previousAccountRead = Task {
            try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        }
        await api.waitForReadRequest()
        store.reset()
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        await api.resumeReadRequest(with: .failure(APIError.invalidToken))
        do {
            try await previousAccountRead.value
            XCTFail("The old account's response must be fenced")
        } catch is CancellationError {
        }
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        XCTAssertEqual(invalidTokenCalls, 0)
        let requests = await api.recordedReadRequests()
        XCTAssertEqual(requests, ["chat::9", "chat::9"])
    }

    func testExplicitMarkUnreadLetsRegisteredTimelineRereadKnownVisibleMessage() async throws {
        let message = try TimelineTestFixtures.message(id: 2, at: 2)
        let chat = ChatListItem(
            id: "chat", unreadCount: 0, lastReadMessageId: message.id,
            lastMessage: message.replyPreview, archived: false, kind: .group)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [chat]))],
            messageResults: ["chat": [.success(try TimelineTestFixtures.page([message]))]],
            readResults: [.success(.init(lastReadMessageId: message.id, unreadCount: 0))],
            unreadResults: [
                .failure(APIError.unavailable),
                .success(.init(lastReadMessageId: nil, unreadCount: 1)),
            ],
            stateResults: [.success(.init(lastReadMessageId: message.id, unreadCount: 0))])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages,
            markRead: { id in
                try await store.markRead(chatID: "chat", threadID: nil, messageID: id)
            })
        store.registerTimeline(model)
        model.setReadTrackingActive(true)
        defer { model.close() }
        await model.open()
        if let request = model.updates.value.pendingScroll {
            model.scrollRequestDidFinish(id: request.id)
        }
        let viewport = TimelineViewport(
            firstVisibleIndex: 0, lastVisibleIndex: model.rows.count - 1,
            distanceToTop: 0, distanceToBottom: 0, height: 400,
            visibleMessageIDs: [message.id], visibleMessageEndIDs: [message.id])
        model.viewportDidChange(viewport, reason: .layout, revision: model.updates.value.revision)
        await store.performListAction(.markUnread, conversation: .init(chatID: "chat"))
        model.viewportDidChange(viewport, reason: .layout, revision: model.updates.value.revision)
        try await Task.sleep(for: .milliseconds(600))
        let afterFailure = await api.recordedReadRequests()
        XCTAssertTrue(afterFailure.isEmpty, "Failed mark-unread must preserve suppression")

        await store.performListAction(.markUnread, conversation: .init(chatID: "chat"))
        model.viewportDidChange(viewport, reason: .layout, revision: model.updates.value.revision)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await api.recordedReadRequests().isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let requests = await api.recordedReadRequests()
        XCTAssertEqual(requests, ["chat::2"])
    }

    func testConversationStatesAreScopedAbsoluteAndFenceLocalWrites() async throws {
        let chat = ChatListItem(id: "chat", unreadCount: 8, archived: false, kind: .group)
        let thread = try ScopeTestFixtures.thread(chatID: "chat", id: 1)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [chat]))],
            threadResults: [.success(.init(threads: [thread]))],
            readResults: [.success(.init(lastReadMessageId: MessageID(9), unreadCount: 0))])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        await store.loadActiveThreads()
        store.setRealtimeStatus(.connected)
        store.setConversationStateScope(
            [.init(chatId: "chat"), .init(chatId: "chat", threadId: MessageID(1))], for: UUID())
        store.beginConversationStatesWatch(requestID: 5)
        let unread = ConversationState(
            chatId: "chat", accessible: true, lastReadMessageId: MessageID(2),
            unreadCount: 3, unreadMentions: 1, unreadReactions: 2)
        await store.applyRealtimeEvent(
            .conversationStates(.init(requestId: 5, full: false, states: [unread])),
            currentUserID: 1)
        XCTAssertEqual(store.state.chats.first?.unreadCount, 8)
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: true,
                    states: [
                        unread,
                        .init(
                            chatId: "chat", threadId: MessageID(1), accessible: true,
                            unreadCount: 4, unreadMentions: 2, unreadReactions: 3),
                        .init(
                            chatId: "unselected", accessible: true, unreadCount: 99,
                            unreadMentions: 99, unreadReactions: 99),
                    ])), currentUserID: 1)
        XCTAssertEqual(store.state.chats.first?.unreadCount, 3)
        XCTAssertEqual(store.state.chats.first?.unreadReactions, 2)
        XCTAssertEqual(store.state.threads.first?.unreadCount, 4)
        XCTAssertEqual(store.state.chats.count, 1)
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: false,
                    states: [
                        .init(
                            chatId: "chat", accessible: true, lastReadMessageId: MessageID(5),
                            unreadCount: 1, unreadMentions: 0, unreadReactions: 0)
                    ])), currentUserID: 1)
        XCTAssertEqual(store.state.chats.first?.unreadCount, 1)
        XCTAssertEqual(store.state.chats.first?.unreadMentions, 0)
        XCTAssertEqual(store.state.chats.first?.unreadReactions, 0)
        XCTAssertEqual(store.state.threads.first?.unreadCount, 4)
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        await store.applyRealtimeEvent(
            .conversationStates(.init(requestId: 5, full: true, states: [unread])), currentUserID: 1
        )
        XCTAssertEqual(store.state.chats.first?.unreadCount, 0)
        XCTAssertEqual(store.state.chats.first?.lastReadMessageId, MessageID(9))
        store.beginConversationStatesWatch(requestID: 6)
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 6, full: true,
                    states: [
                        .init(
                            chatId: "chat", threadId: MessageID(1), accessible: false,
                            unreadCount: 0, unreadMentions: 0, unreadReactions: 0)
                    ])), currentUserID: 1)
        XCTAssertTrue(store.state.threads.isEmpty)
        XCTAssertEqual(store.state.chats.first?.lastReadMessageId, MessageID(9))
    }

    func testIdenticalConversationSnapshotsDoNotPublishSharedUIState() async throws {
        let chat = ChatListItem(
            id: "chat", unreadCount: 0, lastReadMessageId: MessageID(9), archived: false,
            kind: .group)
        let archivedChat = ChatListItem(
            id: "archived", unreadCount: 0, lastReadMessageId: MessageID(9), archived: true,
            kind: .group)
        let read = ReadStateResponse(lastReadMessageId: MessageID(9), unreadCount: 0)
        let thread = try ScopeTestFixtures.thread(chatID: "chat", id: 1)
        let archivedThread = try ScopeTestFixtures.thread(chatID: "chat", id: 2, archived: true)
        let threadRead = ReadStateResponse(lastReadMessageId: nil, unreadCount: 0)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [chat]))],
            threadResults: [.success(.init(threads: [thread]))],
            archivedChatResults: [.success(.init(chats: [archivedChat]))],
            archivedThreadResults: [.success(.init(threads: [archivedThread]))],
            stateResults: [
                .success(read), .success(threadRead), .success(read), .success(threadRead),
            ])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        await store.loadArchivedChats()
        await store.loadActiveThreads()
        await store.loadArchivedThreads()
        store.setRealtimeStatus(.connected)
        var sharedUIChanged = false
        let observation = store.objectWillChange.sink { sharedUIChanged = true }
        defer { observation.cancel() }
        for _ in 0..<2 {
            let chatResponse = try await store.conversationReadState(chatID: "chat", threadID: nil)
            let threadResponse = try await store.conversationReadState(
                chatID: "chat", threadID: "1")
            XCTAssertEqual(chatResponse, read)
            XCTAssertEqual(threadResponse, threadRead)
        }
        let refs: [ConversationRef] = [
            .init(chatId: "chat"), .init(chatId: "archived"),
            .init(chatId: "chat", threadId: MessageID(1)),
            .init(chatId: "chat", threadId: MessageID(2)),
        ]
        store.setConversationStateScope(refs, for: UUID())
        store.beginConversationStatesWatch(requestID: 5)
        let values = refs.map {
            ConversationState(
                chatId: $0.chatId, threadId: $0.threadId, accessible: true,
                lastReadMessageId: $0.threadId == nil ? MessageID(9) : nil,
                unreadCount: 0, unreadMentions: 0,
                unreadReactions: 0)
        }
        for full in [true, false, true] {
            await store.applyRealtimeEvent(
                .conversationStates(.init(requestId: 5, full: full, states: values)),
                currentUserID: 1)
        }
        XCTAssertFalse(
            sharedUIChanged, "Identical HTTP/watch data and watch scope are not UI changes")
        XCTAssertEqual(store.state.chats, [chat])
        XCTAssertEqual(store.state.archivedChats, [archivedChat])
        XCTAssertEqual(store.state.threads, [thread])
        XCTAssertEqual(store.state.archivedThreads, [archivedThread])
        XCTAssertTrue(store.conversationStateReady(chatID: "chat", threadID: "2"))
        let membership = try await store.threadSubscriptionStatus(chatID: "chat", threadID: "2")
        XCTAssertEqual(membership, .init(subscribed: true, archived: true))

        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 5, full: false,
                    states: [
                        .init(
                            chatId: "chat", threadId: MessageID(2), accessible: true,
                            lastReadMessageId: nil, unreadCount: 2, unreadMentions: 1,
                            unreadReactions: 3)
                    ])), currentUserID: 1)
        XCTAssertTrue(sharedUIChanged)
        XCTAssertEqual(store.state.archivedThreads.first?.unreadCount, 2)
        XCTAssertEqual(store.state.archivedThreads.first?.unreadReactions, 3)
        XCTAssertNil(store.state.archivedThreads.first?.lastReadMessageId)
        XCTAssertEqual(store.state.threads, [thread])
    }

    func testRepeatedUnreadAndAccessLossSnapshotsDoNotPublishUnchangedUI() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        store.setRealtimeStatus(.connected)
        store.setConversationStateScope([.init(chatId: "missing")], for: UUID())
        store.beginConversationStatesWatch(requestID: 5)
        store.beginConversationUnreadWatch(requestID: 7)
        let summary = ConversationUnreadSummary(
            key: "groups", unreadAttentionCount: 0, unreadConversationCount: 2,
            unreadMessageCount: 2, unreadUnmutedAttentionCount: 0,
            unreadUnmutedConversationCount: 2, unreadUnmutedMessageCount: 2)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(requestId: 7, full: true, summaries: [summary], appBadgeCount: 2)),
            currentUserID: 1)
        var sharedUIChanged = false
        let observation = store.objectWillChange.sink { sharedUIChanged = true }
        defer { observation.cancel() }
        for full in [true, false, true] {
            await store.applyRealtimeEvent(
                .conversationUnread(
                    .init(requestId: 7, full: full, summaries: [summary], appBadgeCount: 2)),
                currentUserID: 1)
            await store.applyRealtimeEvent(
                .conversationStates(
                    .init(
                        requestId: 5, full: full,
                        states: [
                            .init(
                                chatId: "missing", accessible: false, unreadCount: 0,
                                unreadMentions: 0, unreadReactions: 0)
                        ])), currentUserID: 1)
        }
        XCTAssertFalse(sharedUIChanged)
        XCTAssertEqual(store.state.appBadgeCount, 2)
        XCTAssertEqual(store.state.conversationUnreadSummaries, [summary])
        await store.applyRealtimeEvent(
            .conversationUnread(.init(requestId: 7, full: true, summaries: [])), currentUserID: 1)
        XCTAssertTrue(sharedUIChanged)
        XCTAssertNil(store.state.appBadgeCount)
        XCTAssertTrue(store.state.conversationUnreadSummaries.isEmpty)
    }

    func testConversationScopeCapsListsAndPrioritizesAnUnlistedTimeline() async throws {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let consumer = UUID()
        store.setConversationStateScope(
            (0..<600).map { .init(chatId: String(format: "%04d", $0)) }, for: consumer)
        XCTAssertEqual(store.conversationStateScope.count, 512)
        let model = ConversationTimelineModel(
            chatID: "unlisted", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages)
        store.registerTimeline(model)
        XCTAssertEqual(store.conversationStateScope.count, 512)
        XCTAssertEqual(store.conversationStateScope.first?.chatId, "unlisted")
        store.beginConversationStatesWatch(requestID: 1)
        store.setRealtimeStatus(.connected)
        store.beginConversationStatesWatch(requestID: 2)
        await store.applyRealtimeEvent(
            .conversationStates(
                .init(
                    requestId: 2, full: true,
                    states: [
                        .init(
                            chatId: "unlisted", accessible: true, lastReadMessageId: MessageID(4),
                            unreadCount: 7, unreadMentions: 0, unreadReactions: 0)
                    ])), currentUserID: 1)
        store.unregisterTimeline(model)
        let reopened = ConversationTimelineModel(
            chatID: "unlisted", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages)
        store.registerTimeline(reopened)
        XCTAssertEqual(reopened.state.live.unreadCount, 7)
        store.removeConversationStateScope(for: consumer)
        XCTAssertEqual(store.conversationStateScope, [.init(chatId: "unlisted")])
        store.unregisterTimeline(reopened)
        XCTAssertTrue(store.conversationStateScope.isEmpty)
    }

    func testMessagePreviewAndAbsoluteMembershipDoNotReloadUnrelatedLists() async throws {
        let chat = ChatListItem(id: "chat", unreadCount: 2, archived: false, kind: .group)
        let thread = try ScopeTestFixtures.thread(chatID: "chat", id: 1)
        let api = FakeChatAPI(
            chatResults: [.success(.init(chats: [chat]))],
            threadResults: [.success(.init(threads: [thread]))])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        await store.loadActiveThreads()
        let message = try TimelineTestFixtures.message(id: 10, at: 10)
        await store.applyRealtimeEvent(.message(message), currentUserID: 1)
        XCTAssertEqual(store.state.chats.first?.lastMessage?.id, message.id)
        let archived = ThreadSubscriptionStatus(subscribed: true, archived: true)
        await store.applyRealtimeEvent(
            .threadMembershipChanged(.init(threadRootId: "1", chatId: "chat", status: archived)),
            currentUserID: 1)
        await store.applyRealtimeEvent(
            .threadMembershipChanged(.init(threadRootId: "1", chatId: "chat", status: archived)),
            currentUserID: 1)
        XCTAssertTrue(store.state.threads.isEmpty)
        XCTAssertEqual(store.state.archivedThreads.first?.archived, true)
        let cached = try await store.threadSubscriptionStatus(chatID: "chat", threadID: "1")
        XCTAssertEqual(cached, archived)
        try await Task.sleep(for: .milliseconds(350))
        let queries = await api.recordedChatQueries()
        XCTAssertEqual(queries.count, 1)
    }

    func testStateWatchErrorsFallBackToHTTPWithoutLosingPartialFrameFence() async throws {
        let api = FakeChatAPI(
            chatResults: [
                .success(
                    .init(chats: [
                        .init(id: "chat", unreadCount: 8, archived: false, kind: .group)
                    ]))
            ],
            stateResults: [.success(.init(lastReadMessageId: MessageID(4), unreadCount: 1))])
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        store.setRealtimeStatus(.connected)
        store.setConversationStateScope([.init(chatId: "chat")], for: UUID())
        store.beginConversationStatesWatch(requestID: 4)
        let unread = ConversationState(
            chatId: "chat", accessible: true, unreadCount: 3, unreadMentions: 0, unreadReactions: 0)
        await store.applyRealtimeEvent(
            .conversationStates(.init(requestId: 4, full: true, states: [unread])), currentUserID: 1
        )
        let cached = try await store.conversationReadState(chatID: "chat", threadID: nil)
        XCTAssertEqual(cached.unreadCount, 3)
        let initialRequests = await api.recordedStateRequests()
        XCTAssertTrue(initialRequests.isEmpty)
        await store.applyRealtimeEvent(
            .conversationStatesError(.init(requestId: 3)), currentUserID: 1)
        XCTAssertTrue(store.conversationStateReady(chatID: "chat", threadID: nil))
        await store.applyRealtimeEvent(
            .conversationStatesError(.init(requestId: 4)), currentUserID: 1)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.state.chats.first?.unreadCount != 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.state.chats.first?.unreadCount, 1)
        await store.applyRealtimeEvent(
            .conversationStates(.init(requestId: 4, full: false, states: [unread])),
            currentUserID: 1)
        XCTAssertEqual(store.state.chats.first?.unreadCount, 1)
        let requests = await api.recordedStateRequests()
        XCTAssertEqual(requests, ["chat:"])
    }

    func testHTTPStateStartedBeforeReadCannotReplaceItsCommittedCursor() async throws {
        let api = FakeChatAPI(
            chatResults: [
                .success(
                    .init(chats: [
                        .init(id: "chat", unreadCount: 8, archived: false, kind: .group)
                    ]))
            ],
            readResults: [.success(.init(lastReadMessageId: MessageID(9), unreadCount: 0))],
            suspendStateRequests: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        await store.loadActiveChats()
        let loading = Task { try await store.conversationReadState(chatID: "chat", threadID: nil) }
        await api.waitForStateRequest()
        try await store.markRead(chatID: "chat", threadID: nil, messageID: MessageID(9))
        await api.resumeStateRequest(
            with: .init(lastReadMessageId: MessageID(1), unreadCount: 8))
        let response = try await loading.value
        XCTAssertEqual(response.lastReadMessageId, MessageID(9))
        XCTAssertEqual(store.state.chats.first?.unreadCount, 0)
        XCTAssertEqual(store.state.chats.first?.lastReadMessageId, MessageID(9))
    }
}

private enum FakeChatAPIError: Error { case failed }

@MainActor
private struct DraftHarness {
    let store: ChatStore
    let queue: OutgoingMessageQueue
    let localStore: ChahuaLocalStore
    let probe: DraftStorageProbe
}

@MainActor
private final class DraftStorageProbe {
    enum Failure: Error { case storage, timeout }
    var draftWriteAttempts = 0
    var enqueueAttempts = 0
    var failDraftWrites = false
    var failEnqueue = false
    var onEnqueue: (() async -> Void)?

    func check(_ operation: OutgoingMessageQueue.StorageOperation) async throws {
        if operation == .enqueue {
            enqueueAttempts += 1
            await onEnqueue?()
            if failEnqueue { throw Failure.storage }
        }
        if operation == .saveDraft {
            draftWriteAttempts += 1
            if failDraftWrites { throw Failure.storage }
        }
    }
}

func nativeChatFixture(_ chat: ChatListItem, latest: MessageResponse? = nil) -> ChatEntry {
    .init(
        read: .init(
            state: .init(
                conversation: .init(chatId: chat.id), category: chat.kind == .group ? .group : .dm,
                archived: chat.archived, muted: chat.isMuted ?? false,
                mutedUntil: chat.mutedUntil, muteOverride: chat.muteOverride,
                lastReadMessageId: chat.lastReadMessageId, unreadMessageCount: chat.unreadCount,
                hasUnreadMention: chat.unreadMentions > 0,
                hasUnreadReaction: chat.unreadReactions > 0),
            peerLastReadMessageId: chat.peerLastReadMessageId),
        kind: chat.kind,
        membershipMessagePolicy: chat.membershipMessagePolicy
            ?? .init(
                visibility: chat.kind == .group ? .members : .nobody, canView: chat.kind == .group),
        name: chat.name ?? "", avatar: chat.avatar, peer: chat.peer,
        lastMessageAt: latest?.createdAt, lastMessage: latest)
}

private func nativeThreadFixture(_ thread: ThreadListItem, reply: MessageResponse? = nil)
    -> ThreadEntry
{
    .init(
        read: .init(
            state: .init(
                conversation: .init(chatId: thread.chatId, threadId: thread.threadRootMessage.id),
                category: .thread, archived: thread.archived, muted: false, subscribed: true,
                lastReadMessageId: thread.lastReadMessageId, unreadMessageCount: thread.unreadCount,
                hasUnreadMention: thread.unreadMentions > 0,
                hasUnreadReaction: thread.unreadReactions > 0),
            peerLastReadMessageId: thread.peerLastReadMessageId),
        chatKind: thread.chatKind, chatName: thread.chatName, chatAvatar: thread.chatAvatar,
        peer: thread.peer, threadRootMessage: thread.threadRootMessage,
        subscribedAt: thread.subscribedAt,
        replyCount: thread.replyCount, lastReplyAt: thread.lastReplyAt, lastReply: reply)
}

actor FakeChatAPI: ChahuaAPIClient, SessionAuthenticating, RealtimeConnectionProviding {
    private var forwardRequests: [SendForwardParams] = []
    private var pendingForwards: [Int: CheckedContinuation<SendForwardResponse, Error>] = [:]
    private var forwardObservers: [Int: CheckedContinuation<Void, Never>] = [:]

    func sendForward(_ params: SendForwardParams) async throws -> SendForwardResponse {
        let index = forwardRequests.count
        forwardRequests.append(params)
        return try await withCheckedThrowingContinuation {
            pendingForwards[index] = $0
            for count in forwardObservers.keys.filter({ $0 <= forwardRequests.count }) {
                forwardObservers.removeValue(forKey: count)?.resume()
            }
        }
    }

    func waitForForwardRequests(_ count: Int) async {
        if forwardRequests.count >= count { return }
        await withCheckedContinuation { forwardObservers[count] = $0 }
    }

    func finishForwardRequest(_ index: Int, with result: Result<SendForwardResponse, Error>) {
        pendingForwards.removeValue(forKey: index)?.resume(with: result)
    }

    func recordedForwardRequests() -> [SendForwardParams] { forwardRequests }

    private var friendRequestsResponse: FriendRequestsResponse?
    private(set) var friendRequestArchivedQueries: [Bool] = []

    func setFriendRequestsResponse(_ response: FriendRequestsResponse) {
        friendRequestsResponse = response
    }

    func listFriendRequests(archived: Bool) async throws -> FriendRequestsResponse {
        friendRequestArchivedQueries.append(archived)
        guard let friendRequestsResponse else { throw APIError.unavailable }
        return friendRequestsResponse
    }
    private var groupUpdateBodies: [UpdateGroupBody] = []
    private var pendingGroupUpdates: [Int: CheckedContinuation<GroupInfoResponse, Error>] = [:]
    private var groupUpdateObservers: [Int: CheckedContinuation<Void, Never>] = [:]
    private var inviteCreateBodies: [CreateGroupInviteBody] = []
    private var pendingInviteCreates: [Int: CheckedContinuation<GroupInvite, Error>] = [:]
    private var inviteCreateObservers: [Int: CheckedContinuation<Void, Never>] = [:]
    private var inviteSendBodies: [SendGroupInviteBody] = []
    private var inviteSendResult: Result<SendGroupInviteResponse, Error> = .failure(
        APIError.unavailable)
    private(set) var sentMessageRequests: [(chatID: String, body: CreateMessageBody)] = []
    private(set) var attachmentConfigRequests = 0
    private(set) var attachmentUploadRequests = 0
    private var sendMessageFailure: APIError = .unavailable
    private var shareFriendRelationship: FriendRelationshipResponse?

    func setSendMessageFailure(_ error: APIError) { sendMessageFailure = error }
    func setDeleteMessageFailure(_ error: APIError) { deleteResults = [.failure(error)] }
    func setShareFriendRelationship(_ relationship: FriendRelationshipResponse) {
        shareFriendRelationship = relationship
    }

    func updateGroup(chatID: String, body: UpdateGroupBody) async throws -> GroupInfoResponse {
        let index = groupUpdateBodies.count
        groupUpdateBodies.append(body)
        return try await withCheckedThrowingContinuation {
            pendingGroupUpdates[index] = $0
            for count in groupUpdateObservers.keys.filter({ $0 <= groupUpdateBodies.count }) {
                groupUpdateObservers.removeValue(forKey: count)?.resume()
            }
        }
    }

    func waitForGroupUpdateRequests(_ count: Int) async {
        if groupUpdateBodies.count >= count { return }
        await withCheckedContinuation { groupUpdateObservers[count] = $0 }
    }

    func finishGroupUpdate(_ index: Int, with result: Result<GroupInfoResponse, Error>) {
        pendingGroupUpdates.removeValue(forKey: index)?.resume(with: result)
    }

    func recordedGroupUpdateBodies() -> [UpdateGroupBody] { groupUpdateBodies }

    func listGroupInvites(chatID: String, activeOnly: Bool, after: String?) async throws
        -> GroupInvitesPage
    {
        try JSONDecoder().decode(GroupInvitesPage.self, from: Data(#"{"invites":[]}"#.utf8))
    }

    func createGroupInvite(body: CreateGroupInviteBody) async throws -> GroupInvite {
        let index = inviteCreateBodies.count
        inviteCreateBodies.append(body)
        return try await withCheckedThrowingContinuation {
            pendingInviteCreates[index] = $0
            for count in inviteCreateObservers.keys.filter({ $0 <= inviteCreateBodies.count }) {
                inviteCreateObservers.removeValue(forKey: count)?.resume()
            }
        }
    }

    func waitForInviteCreateRequests(_ count: Int) async {
        if inviteCreateBodies.count >= count { return }
        await withCheckedContinuation { inviteCreateObservers[count] = $0 }
    }

    func finishInviteCreate(_ index: Int, with result: Result<GroupInvite, Error>) {
        pendingInviteCreates.removeValue(forKey: index)?.resume(with: result)
    }

    func recordedInviteCreateBodies() -> [CreateGroupInviteBody] { inviteCreateBodies }

    func sendGroupInvite(body: SendGroupInviteBody) async throws -> SendGroupInviteResponse {
        inviteSendBodies.append(body)
        return try inviteSendResult.get()
    }

    func setInviteSendResult(_ result: Result<SendGroupInviteResponse, Error>) {
        inviteSendResult = result
    }

    func recordedInviteSendBodies() -> [SendGroupInviteBody] { inviteSendBodies }
    var chatQueries: [ListChatsQuery] = []
    private var threadQueries: [ListThreadsQuery] = []
    private var receiptVisibility: ReadReceiptVisibility = .friends
    private var receiptOverrides: [Int32: FriendReadReceiptOverride] = [:]
    private var presenceOverrides: [Int32: FriendPresenceOverride] = [:]
    private var privacyWriteFailure = false
    private(set) var privacyWriteCount = 0
    private var holdsPrivacyWrite = false
    private var pendingPrivacyWrite: CheckedContinuation<Void, Never>?
    private var privacyWriteObserver: CheckedContinuation<Void, Never>?

    func setPrivacyWriteFailure(_ value: Bool) { privacyWriteFailure = value }
    func holdPrivacyWrite() { holdsPrivacyWrite = true }
    func waitForPrivacyWrite() async {
        if pendingPrivacyWrite != nil { return }
        await withCheckedContinuation { privacyWriteObserver = $0 }
    }
    func releasePrivacyWrite() {
        pendingPrivacyWrite?.resume()
        pendingPrivacyWrite = nil
    }
    private func preparePrivacyWrite() async throws {
        privacyWriteCount += 1
        if holdsPrivacyWrite {
            holdsPrivacyWrite = false
            await withCheckedContinuation {
                pendingPrivacyWrite = $0
                privacyWriteObserver?.resume()
                privacyWriteObserver = nil
            }
        }
        if privacyWriteFailure { throw APIError.unavailable }
    }
    func privacyExceptions(kind: PrivacyExceptionKind) async throws -> PrivacyExceptionsResponse {
        let pairs: [(Int32, Bool)]
        switch kind {
        case .presence:
            pairs = presenceOverrides.compactMap { uid, value in
                value == .inherit ? nil : (uid, value == .share)
            }
        case .readReceipts:
            pairs = receiptOverrides.compactMap { uid, value in
                value == .inherit ? nil : (uid, value == .share)
            }
        }
        return .init(
            exceptions: pairs.sorted { $0.0 < $1.0 }.map {
                .init(user: .init(uid: $0.0, username: "Friend", gender: 0), share: $0.1)
            })
    }
    func clearPrivacyExceptions(kind: PrivacyExceptionKind) async throws {
        try await preparePrivacyWrite()
        switch kind {
        case .presence: presenceOverrides = [:]
        case .readReceipts: receiptOverrides = [:]
        }
    }
    func friendPresenceSettings(peerUID: Int32) async throws -> FriendPresenceSettingsResponse {
        .init(override: presenceOverrides[peerUID] ?? .inherit)
    }
    func updateFriendPresenceSettings(peerUID: Int32, override: FriendPresenceOverride)
        async throws -> FriendPresenceSettingsResponse
    {
        try await preparePrivacyWrite()
        presenceOverrides[peerUID] = override
        return .init(override: override)
    }
    private var bulkDeleteResults: [Result<BulkDeletedPayload, Error>] = []
    private var bulkDeleteIDs: [[MessageID]] = []
    private var pendingJoinRequestPage: CheckedContinuation<InviteJoinRequestsPage, Never>?
    private var pageRequested: CheckedContinuation<Void, Never>?

    func listInviteJoinRequests(chatID: String, after: String?) async throws
        -> InviteJoinRequestsPage
    {
        await withCheckedContinuation {
            pendingJoinRequestPage = $0
            pageRequested?.resume()
            pageRequested = nil
        }
    }

    func waitForJoinRequestPage() async {
        if pendingJoinRequestPage != nil { return }
        await withCheckedContinuation { pageRequested = $0 }
    }

    func finishJoinRequestPage(_ page: InviteJoinRequestsPage) {
        pendingJoinRequestPage?.resume(returning: page)
        pendingJoinRequestPage = nil
    }

    func decideInviteJoinRequest(id: String, decision: InviteJoinRequestDecision) async throws
        -> InviteJoinRequest
    {
        try JSONDecoder().decode(
            InviteJoinRequest.self,
            from: Data(
                #"{"id":"\#(id)","inviteId":"invite-code","chatId":"group","applicantUid":2,"status":"approved","createdAt":0}"#
                    .utf8))
    }

    private var inviteCardCodes: [String] = []
    private var pendingInviteCards: [Int: CheckedContinuation<GroupInfoResponse, Error>] = [:]
    private var inviteCardObservers: [Int: CheckedContinuation<Void, Never>] = [:]
    private(set) var inviteApplications: [String?] = []

    func groupInviteCard(code: String) async throws -> GroupInviteCard {
        let index = inviteCardCodes.count
        inviteCardCodes.append(code)
        let chat: GroupInfoResponse = try await withCheckedThrowingContinuation {
            pendingInviteCards[index] = $0
            for count in inviteCardObservers.keys.filter({ $0 <= inviteCardCodes.count }) {
                inviteCardObservers.removeValue(forKey: count)?.resume()
            }
        }
        return try JSONDecoder().decode(GroupInviteCard.self, from: JSONEncoder().encode(chat))
    }

    func waitForInviteCardRequests(_ count: Int) async {
        if inviteCardCodes.count >= count { return }
        await withCheckedContinuation { inviteCardObservers[count] = $0 }
    }

    func finishInviteCard(_ index: Int, with result: Result<GroupInfoResponse, Error>) {
        pendingInviteCards.removeValue(forKey: index)?.resume(with: result)
    }

    func recordedInviteCardCodes() -> [String] { inviteCardCodes }

    func applyForGroupInvite(code: String, verificationMessage: String?) async throws
        -> InviteJoinRequest
    {
        inviteApplications.append(verificationMessage)
        return try JSONDecoder().decode(
            InviteJoinRequest.self,
            from: Data(
                #"{"id":"1","inviteId":"invite-code","chatId":"group","applicantUid":1,"status":"pending","createdAt":0}"#
                    .utf8))
    }

    private var invitePreviewCodes: [String] = []
    private var inviteRedeemCodes: [String] = []
    private var pendingInvitePreviews: [Int: CheckedContinuation<GroupInvitePreview, Error>] = [:]
    private var pendingInviteRedemptions: [Int: CheckedContinuation<GroupInfoResponse, Error>] = [:]
    private var invitePreviewObservers: [Int: CheckedContinuation<Void, Never>] = [:]
    private var inviteRedeemObservers: [Int: CheckedContinuation<Void, Never>] = [:]

    func searchUsers(query: String) async throws -> SearchUsersResponse {
        try JSONDecoder().decode(
            SearchUsersResponse.self,
            from: Data(
                #"{"members":[{"uid":42,"username":"Directory person","gender":0}],"excluded":[]}"#
                    .utf8))
    }

    func searchJoinedGroups(query: String, after: String?) async throws -> SocialGroupsResponse {
        try JSONDecoder().decode(
            SocialGroupsResponse.self,
            from: Data(#"{"groups":[{"id":"directory-group","name":"Directory group"}]}"#.utf8))
    }

    func previewGroupInvite(code: String) async throws -> GroupInvitePreview {
        let index = invitePreviewCodes.count
        invitePreviewCodes.append(code)
        return try await withCheckedThrowingContinuation {
            pendingInvitePreviews[index] = $0
            for count in invitePreviewObservers.keys.filter({ $0 <= invitePreviewCodes.count }) {
                invitePreviewObservers.removeValue(forKey: count)?.resume()
            }
        }
    }

    func redeemGroupInvite(code: String) async throws -> GroupInfoResponse {
        let index = inviteRedeemCodes.count
        inviteRedeemCodes.append(code)
        return try await withCheckedThrowingContinuation {
            pendingInviteRedemptions[index] = $0
            for count in inviteRedeemObservers.keys.filter({ $0 <= inviteRedeemCodes.count }) {
                inviteRedeemObservers.removeValue(forKey: count)?.resume()
            }
        }
    }

    func waitForInvitePreviewRequests(_ count: Int) async {
        if invitePreviewCodes.count >= count { return }
        await withCheckedContinuation { invitePreviewObservers[count] = $0 }
    }

    func waitForInviteRedeemRequests(_ count: Int) async {
        if inviteRedeemCodes.count >= count { return }
        await withCheckedContinuation { inviteRedeemObservers[count] = $0 }
    }

    func finishInvitePreview(_ index: Int, with result: Result<GroupInvitePreview, Error>) {
        pendingInvitePreviews.removeValue(forKey: index)?.resume(with: result)
    }

    func finishInviteRedemption(_ index: Int, with result: Result<GroupInfoResponse, Error>) {
        pendingInviteRedemptions.removeValue(forKey: index)?.resume(with: result)
    }

    func recordedInvitePreviewCodes() -> [String] { invitePreviewCodes }
    func recordedInviteRedeemCodes() -> [String] { inviteRedeemCodes }

    private var stickerDiscoveryRequests:
        [(query: String?, sort: StickerPackSort, limit: Int, offset: Int)] = []
    private var pendingStickerDiscovery:
        [Int: CheckedContinuation<StickerPackDiscoveryResponse, Error>] = [:]
    private var stickerDiscoveryObservers: [Int: CheckedContinuation<Void, Never>] = [:]

    func discoverStickerPacks(
        query: String?, sort: StickerPackSort, limit: Int, offset: Int
    ) async throws -> StickerPackDiscoveryResponse {
        let index = stickerDiscoveryRequests.count
        stickerDiscoveryRequests.append((query, sort, limit, offset))
        // Intentionally deliver even after cancellation, exercising the consumer's
        // stale-query and account fences rather than relying on transport timing.
        return try await withCheckedThrowingContinuation { continuation in
            pendingStickerDiscovery[index] = continuation
            let ready = stickerDiscoveryObservers.keys.filter {
                $0 <= stickerDiscoveryRequests.count
            }
            for count in ready {
                stickerDiscoveryObservers.removeValue(forKey: count)?.resume()
            }
        }
    }

    func waitForStickerDiscoveryRequests(_ count: Int) async {
        if stickerDiscoveryRequests.count >= count { return }
        await withCheckedContinuation { stickerDiscoveryObservers[count] = $0 }
    }

    func finishStickerDiscovery(
        _ index: Int, with result: Result<StickerPackDiscoveryResponse, Error>
    ) {
        pendingStickerDiscovery.removeValue(forKey: index)?.resume(with: result)
    }

    func recordedStickerDiscoveryRequests()
        -> [(query: String?, sort: StickerPackSort, limit: Int, offset: Int)]
    {
        stickerDiscoveryRequests
    }

    func setBulkDeleteResults(_ results: [Result<BulkDeletedPayload, Error>]) {
        bulkDeleteResults = results
    }

    func recordedBulkDeleteIDs() -> [[MessageID]] { bulkDeleteIDs }

    private var chatSavedResults: [Result<ListSavedMessagesResponse, Error>] = []
    private var saveResult: SavedMessageResponse?
    private var authenticatedProfile: MeResponse?
    private var holdMe = false
    private var installedToken: String?
    private var refreshHandler: RefreshHandler?
    private var nextRefreshedToken: String?

    func refreshOnNextMe(_ token: String) { nextRefreshedToken = token }
    private var heldMe: CheckedContinuation<MeResponse, Error>?
    private var meWaiter: CheckedContinuation<Void, Never>?
    private(set) var meRequestCount = 0

    func holdNextMeRequest() { holdMe = true }

    func waitForMeRequest() async {
        guard heldMe == nil else { return }
        await withCheckedContinuation { meWaiter = $0 }
    }

    func releaseMeRequest(_ response: MeResponse) {
        heldMe?.resume(returning: response)
        heldMe = nil
    }
    private var authenticationFailure: APIError?
    func setAuthenticationFailure(_ error: APIError?) {
        authenticationFailure = error
    }

    func setAuthenticatedProfile(_ profile: MeResponse) {
        authenticatedProfile = profile
    }

    func openRealtimeConnection(unreadSync: Int?) async throws -> any RealtimeConnection {
        throw APIError.unavailable
    }

    func setSaveResult(_ result: SavedMessageResponse) {
        saveResult = result
    }

    func saveMessage(messageID: MessageID) async throws -> SavedMessageResponse {
        guard let saveResult, saveResult.originalMessageId == messageID else {
            throw APIError.unavailable
        }
        return saveResult
    }

    func removeSavedMessage(originalMessageID: MessageID) async throws {
        guard saveResult?.originalMessageId == originalMessageID else { throw APIError.unavailable }
        saveResult = nil
    }

    func setChatSavedResults(_ results: [Result<ListSavedMessagesResponse, Error>]) {
        chatSavedResults = results
    }

    func listChatSavedMessages(chatID: String, before: String?, limit: Int)
        async throws -> ListSavedMessagesResponse
    {
        guard !chatSavedResults.isEmpty else { throw APIError.unavailable }
        return try chatSavedResults.removeFirst().get()
    }

    enum ForwardedRequest: Equatable, Sendable {
        case chat(chatID: String, messageID: MessageID, bundleID: String?)
        case saved(savedMessageID: String, bundleID: String?)
    }
    private var forwardedRequests: [ForwardedRequest] = []
    private var forwardedResponses: [ForwardedMessagesResponse] = []
    private var conversationPageGroup: GroupInfoResponse?
    private var notificationMessage: MessageResponse?
    func setNotificationMessage(_ message: MessageResponse) { notificationMessage = message }
    private var holdsNextMessageUpdate = false
    private var heldMessageUpdate: CheckedContinuation<MessageResponse, Error>?
    private(set) var messageUpdateBodies: [UpdateMessageBody] = []
    private var messageUpdateResults: [Result<MessageResponse, Error>] = []

    func setMessageUpdateResults(_ results: [Result<MessageResponse, Error>]) {
        messageUpdateResults = results
    }

    func holdNextMessageUpdate() { holdsNextMessageUpdate = true }

    func finishMessageUpdate(with result: Result<MessageResponse, Error>) {
        heldMessageUpdate?.resume(with: result)
        heldMessageUpdate = nil
    }

    func updateMessage(chatID: String, messageID: MessageID, body: UpdateMessageBody) async throws
        -> MessageResponse
    {
        messageUpdateBodies.append(body)
        if !messageUpdateResults.isEmpty { return try messageUpdateResults.removeFirst().get() }
        guard holdsNextMessageUpdate else { throw APIError.unavailable }
        holdsNextMessageUpdate = false
        return try await withCheckedThrowingContinuation {
            heldMessageUpdate = $0
        }
    }

    private var notificationMessageError: APIError?
    func setNotificationMessageError(_ error: APIError) { notificationMessageError = error }
    private var suspendsNotificationPreferences = false
    private var pendingNotificationPreferences:
        [Bool: CheckedContinuation<NotificationSettingsResponse, Error>] = [:]
    private var notificationPreferenceObservers: [Bool: CheckedContinuation<Void, Never>] = [:]

    func suspendNotificationPreferences() { suspendsNotificationPreferences = true }

    func waitForNotificationPreferenceRequest(saving: Bool) async {
        if pendingNotificationPreferences[saving] != nil { return }
        await withCheckedContinuation { notificationPreferenceObservers[saving] = $0 }
    }

    func resumeNotificationPreferenceRequest(saving: Bool, response: NotificationSettingsResponse) {
        pendingNotificationPreferences.removeValue(forKey: saving)?.resume(returning: response)
    }

    private func notificationPreferenceRequest(saving: Bool) async throws
        -> NotificationSettingsResponse
    {
        guard suspendsNotificationPreferences else { throw APIError.unavailable }
        return try await withCheckedThrowingContinuation {
            pendingNotificationPreferences[saving] = $0
            notificationPreferenceObservers.removeValue(forKey: saving)?.resume()
        }
    }

    func notificationSettings() async throws -> NotificationSettingsResponse {
        try await notificationPreferenceRequest(saving: false)
    }

    func updateNotificationSettings(_ request: UpdateNotificationSettingsRequest) async throws
        -> NotificationSettingsResponse
    {
        try await notificationPreferenceRequest(saving: true)
    }

    func setConversationPageMetadata(group: GroupInfoResponse) {
        conversationPageGroup = group
    }

    private var policyMessagePages: [ConversationKey: ListMessagesResponse] = [:]
    private var policyTargetedChats: [String: ChatListItem] = [:]
    private var policySpeakingMutation: GroupSpeakingModeResponse?
    private var suspendsNextPolicyGroupInfo = false
    private var pendingPolicyGroupInfo: CheckedContinuation<GroupInfoResponse, Error>?
    private var policyGroupInfoObserver: CheckedContinuation<Void, Never>?

    func setPolicyMessagePage(
        _ messages: [MessageResponse], chatID: String, threadID: String? = nil
    ) {
        policyMessagePages[.init(chatID: chatID, threadID: threadID)] = .init(messages: messages)
    }

    func setPolicyTargetedChat(_ chat: ChatListItem) {
        policyTargetedChats[chat.id] = chat
    }

    private var chatSettings = ChatSettings(showMembershipMessages: true)
    private(set) var chatSettingsBodies: [UpdateChatSettingsBody] = []
    var failChatSettings = false

    func setChatSettingsFailure(_ fail: Bool) { failChatSettings = fail }

    func updateChatSettings(_ body: UpdateChatSettingsBody) async throws -> ChatSettings {
        chatSettingsBodies.append(body)
        if failChatSettings { throw APIError.unavailable }
        chatSettings = .init(
            showMembershipMessages: body.showMembershipMessages
                ?? chatSettings.showMembershipMessages,
            showUnreadMessageCount: body.showUnreadMessageCount
                ?? chatSettings.showUnreadMessageCount)
        return chatSettings
    }

    func setPolicySpeakingMutation(_ response: GroupSpeakingModeResponse) {
        policySpeakingMutation = response
    }

    func updateGroupSpeakingMode(chatID: String, speakingMode: SpeakingMode) async throws
        -> GroupSpeakingModeResponse
    {
        guard let response = policySpeakingMutation, response.chatId == chatID,
            response.speakingMode == speakingMode
        else { throw APIError.unavailable }
        return response
    }

    func suspendNextPolicyGroupInfo() { suspendsNextPolicyGroupInfo = true }

    func waitForPolicyGroupInfo() async {
        if pendingPolicyGroupInfo != nil { return }
        await withCheckedContinuation { policyGroupInfoObserver = $0 }
    }

    func resumePolicyGroupInfo(with response: GroupInfoResponse) {
        pendingPolicyGroupInfo?.resume(returning: response)
        pendingPolicyGroupInfo = nil
    }

    func listPins(chatID: String, threadID: String?) async throws -> ListPinsResponse {
        guard conversationPageGroup?.id == chatID else { throw APIError.unavailable }
        return .init(pins: [])
    }
    private var suspendNextForwarded = false
    private var pendingForwardedRequest: CheckedContinuation<ForwardedMessagesResponse, Error>?
    private var forwardedRequestObserver: CheckedContinuation<Void, Never>?
    private var messageChatIDs: [String] = []

    func setForwardedResponses(_ responses: [ForwardedMessagesResponse]) {
        forwardedResponses = responses
    }

    func suspendNextForwardedRequest() { suspendNextForwarded = true }

    func getForwardedMessages(chatID: String, messageID: MessageID, bundleID: String?)
        async throws -> ForwardedMessagesResponse
    {
        forwardedRequests.append(.chat(chatID: chatID, messageID: messageID, bundleID: bundleID))
        return try await readForwardedResponse()
    }

    func getSavedForwardedMessages(savedMessageID: String, bundleID: String?)
        async throws -> ForwardedMessagesResponse
    {
        forwardedRequests.append(.saved(savedMessageID: savedMessageID, bundleID: bundleID))
        return try await readForwardedResponse()
    }

    private func readForwardedResponse() async throws -> ForwardedMessagesResponse {
        if suspendNextForwarded {
            suspendNextForwarded = false
            // Deliberately ignore cancellation, just like an already delivered
            // transport response, so the session's generation fence is exercised.
            return try await withCheckedThrowingContinuation { continuation in
                pendingForwardedRequest = continuation
                forwardedRequestObserver?.resume()
                forwardedRequestObserver = nil
            }
        }
        guard !forwardedResponses.isEmpty else { throw APIError.unavailable }
        return forwardedResponses.removeFirst()
    }

    func waitForForwardedRequest() async {
        if pendingForwardedRequest != nil { return }
        await withCheckedContinuation { forwardedRequestObserver = $0 }
    }

    func resumeForwardedRequest(with response: ForwardedMessagesResponse) {
        pendingForwardedRequest?.resume(returning: response)
        pendingForwardedRequest = nil
    }

    func recordedForwardedRequests() -> [ForwardedRequest] { forwardedRequests }
    func recordedMessageChatIDs() -> [String] { messageChatIDs }

    func readReceipt(chatID: String, threadID: MessageID?) async throws -> ReadReceiptResponse {
        ReadReceiptResponse()
    }
    func readReceiptSettings() async throws -> ReadReceiptSettingsResponse {
        .init(visibility: receiptVisibility)
    }
    func updateReadReceiptSettings(visibility: ReadReceiptVisibility) async throws
        -> ReadReceiptSettingsResponse
    {
        receiptVisibility = visibility
        return .init(visibility: visibility)
    }
    func friendReadReceiptSettings(peerUID: Int32) async throws -> FriendReadReceiptSettingsResponse
    {
        .init(override: receiptOverrides[peerUID] ?? .inherit)
    }
    func updateFriendReadReceiptSettings(peerUID: Int32, override: FriendReadReceiptOverride)
        async throws -> FriendReadReceiptSettingsResponse
    {
        try await preparePrivacyWrite()
        receiptOverrides[peerUID] = override
        return .init(override: override)
    }
    private var chatResults: [Result<ListChatsResponse, Error>]
    private var threadResults: [Result<ListThreadsResponse, Error>]
    private var archivedChatResults: [Result<ListChatsResponse, Error>]
    private var archivedThreadResults: [Result<ListThreadsResponse, Error>]
    private var removeMemberResults: [Result<Void, Error>]
    private var notificationResults: [Result<ChatNotificationSettingResponse, Error>]
    private var readResults: [Result<ReadStateResponse, Error>]
    private var readRequests: [String] = []
    private var suspendNextRead = false
    private var pendingReadRequest: CheckedContinuation<ReadStateResponse, Error>?
    private var readRequestObserver: CheckedContinuation<Void, Never>?
    private var stateResults: [Result<ReadStateResponse, Error>]
    private var stateRequests: [String] = []
    private var readTargetLookups: [MessageID] = []
    private let suspendStateRequests: Bool
    private var pendingStateRequest: CheckedContinuation<ReadStateResponse, Error>?
    private var stateRequestObserver: CheckedContinuation<Void, Never>?
    private var unreadResults: [Result<ReadStateResponse, Error>]
    private var archiveResults: [Result<Void, Error>]
    private var deleteResults: [Result<Void, Error>]
    private var messageResults: [String: [Result<ListMessagesResponse, Error>]]
    private let suspendChatRequests: Bool
    private let suspendArchivedChatRequests: Bool
    private var pendingChatRequest: CheckedContinuation<ListChatsResponse, Error>?
    private var chatRequestObserver: CheckedContinuation<Void, Never>?
    private var unreadMentionsResults: [Result<UnreadMentionIDsResponse, Error>]
    private var unreadReactionsResults: [Result<UnreadReactionIDsResponse, Error>]
    private var reactionAckResults: [Result<UnreadReactionsAckResponse, Error>]
    struct ReactionAckRequest: Equatable, Sendable {
        let chatID: String
        let threadID: MessageID?
        let readThrough: String?
    }
    private var reactionAckRequests: [ReactionAckRequest] = []
    private enum UnexpectedActivityCall: Error { case missingResult }

    init(
        chatResults: [Result<ListChatsResponse, Error>] = [],
        threadResults: [Result<ListThreadsResponse, Error>] = [],
        archivedChatResults: [Result<ListChatsResponse, Error>] = [],
        archivedThreadResults: [Result<ListThreadsResponse, Error>] = [],
        removeMemberResults: [Result<Void, Error>] = [],
        notificationResults: [Result<ChatNotificationSettingResponse, Error>] = [],
        messageResults: [String: [Result<ListMessagesResponse, Error>]] = [:],
        readResults: [Result<ReadStateResponse, Error>] = [],
        unreadResults: [Result<ReadStateResponse, Error>] = [],
        archiveResults: [Result<Void, Error>] = [],
        deleteResults: [Result<Void, Error>] = [],
        unreadMentionsResults: [Result<UnreadMentionIDsResponse, Error>] = [],
        unreadReactionsResults: [Result<UnreadReactionIDsResponse, Error>] = [],
        reactionAckResults: [Result<UnreadReactionsAckResponse, Error>] = [],
        stateResults: [Result<ReadStateResponse, Error>] = [],
        suspendStateRequests: Bool = false,
        suspendChatRequests: Bool = false,
        suspendArchivedChatRequests: Bool = false
    ) {
        self.chatResults = chatResults
        self.threadResults = threadResults
        self.archivedChatResults = archivedChatResults
        self.archivedThreadResults = archivedThreadResults
        self.removeMemberResults = removeMemberResults
        self.notificationResults = notificationResults
        self.messageResults = messageResults
        self.readResults = readResults
        self.unreadResults = unreadResults
        self.archiveResults = archiveResults
        self.deleteResults = deleteResults
        self.unreadMentionsResults = unreadMentionsResults
        self.unreadReactionsResults = unreadReactionsResults
        self.reactionAckResults = reactionAckResults
        self.stateResults = stateResults
        self.suspendStateRequests = suspendStateRequests
        self.suspendChatRequests = suspendChatRequests
        self.suspendArchivedChatRequests = suspendArchivedChatRequests
    }

    func chatReadState(chatID: String) async throws -> ReadStateResponse {
        try await readState(chatID: chatID, threadID: nil)
    }

    func threadReadState(chatID: String, threadID: String) async throws -> ReadStateResponse {
        try await readState(chatID: chatID, threadID: threadID)
    }

    private func readState(chatID: String, threadID: String?) async throws -> ReadStateResponse {
        stateRequests.append(chatID + ":" + (threadID ?? ""))
        if suspendStateRequests {
            stateRequestObserver?.resume()
            stateRequestObserver = nil
            return try await withCheckedThrowingContinuation { pendingStateRequest = $0 }
        }
        guard !stateResults.isEmpty else { throw APIError.unavailable }
        return try stateResults.removeFirst().get()
    }

    func recordedStateRequests() -> [String] { stateRequests }

    func waitForStateRequest() async {
        if pendingStateRequest != nil { return }
        await withCheckedContinuation { stateRequestObserver = $0 }
    }

    func resumeStateRequest(with response: ReadStateResponse) {
        pendingStateRequest?.resume(returning: response)
        pendingStateRequest = nil
    }

    func failStateRequest(_ error: any Error) {
        pendingStateRequest?.resume(throwing: error)
        pendingStateRequest = nil
    }

    func unreadMentions(chatID: String, threadID: MessageID?) async throws
        -> UnreadMentionIDsResponse
    {
        guard !unreadMentionsResults.isEmpty else { throw UnexpectedActivityCall.missingResult }
        return try unreadMentionsResults.removeFirst().get()
    }
    func unreadReactions(chatID: String, threadID: MessageID?, after: String?) async throws
        -> UnreadReactionIDsResponse
    {
        guard !unreadReactionsResults.isEmpty else { throw UnexpectedActivityCall.missingResult }
        return try unreadReactionsResults.removeFirst().get()
    }
    func acknowledgeReactions(chatID: String, threadID: MessageID?, readThrough: String?)
        async throws -> UnreadReactionsAckResponse
    {
        reactionAckRequests.append(
            .init(chatID: chatID, threadID: threadID, readThrough: readThrough))
        guard !reactionAckResults.isEmpty else { throw UnexpectedActivityCall.missingResult }
        return try reactionAckResults.removeFirst().get()
    }
    func recordedReactionAckRequests() -> [ReactionAckRequest] { reactionAckRequests }

    func appendMessageResult(chatID: String, page: ListMessagesResponse) {
        messageResults[chatID, default: []].append(.success(page))
    }

    func appendChatResult(_ page: ListChatsResponse) {
        chatResults.append(.success(page))
    }

    func authenticate(candidateJWT: String) async throws -> MeResponse {
        if let authenticationFailure { throw authenticationFailure }
        guard let authenticatedProfile else { throw APIError.unavailable }
        return authenticatedProfile
    }
    func installStoredSession(
        _ token: String?, onRefresh: RefreshHandler?
    ) {
        installedToken = token
        refreshHandler = onRefresh
    }
    func authorizeStoredSession(expectedToken: String) throws {}
    func createDevSession(uid: Int32, clientID: String) async throws -> String {
        throw APIError.unavailable
    }
    func me() async throws -> MeResponse {
        meRequestCount += 1
        if let nextRefreshedToken, let installedToken, let refreshHandler {
            self.nextRefreshedToken = nil
            try await refreshHandler(installedToken, nextRefreshedToken)
            self.installedToken = nextRefreshedToken
        }
        if holdMe {
            holdMe = false
            return try await withCheckedThrowingContinuation {
                heldMe = $0
                meWaiter?.resume()
                meWaiter = nil
            }
        }
        return try await authenticate(candidateJWT: "")
    }
    func attachmentConfig() async throws -> AttachmentConfigResponse {
        attachmentConfigRequests += 1
        throw APIError.unavailable
    }
    func requestAttachmentUpload(
        fileName: String, contentType: String, purpose: AttachmentUploadPurpose,
        size: Int64, width: Int, height: Int
    ) async throws -> OutgoingUploadAllocation {
        attachmentUploadRequests += 1
        throw APIError.unavailable
    }
    func groupInfo(chatID: String) async throws -> GroupInfoResponse {
        if suspendsNextPolicyGroupInfo {
            suspendsNextPolicyGroupInfo = false
            return try await withCheckedThrowingContinuation {
                pendingPolicyGroupInfo = $0
                policyGroupInfoObserver?.resume()
                policyGroupInfoObserver = nil
            }
        }
        guard let group = conversationPageGroup, group.id == chatID else {
            throw APIError.unavailable
        }
        return group
    }
    private var memberPage: ListMembersResponse?
    private(set) var lastMemberQuery: ListMembersQuery?
    func setMemberPage(_ page: ListMembersResponse) { memberPage = page }
    func listMembers(chatID: String, query: ListMembersQuery) async throws -> ListMembersResponse {
        lastMemberQuery = query
        guard let memberPage else { throw APIError.unavailable }
        return memberPage
    }
    func updateGroupMemberRole(chatID: String, uid: Int32, role: GroupRole) async throws
        -> MemberResponse
    { throw APIError.unavailable }
    func removeGroupMember(chatID: String, uid: Int32, deleteMessages: MemberMessageRecall?)
        async throws
    {
        guard !removeMemberResults.isEmpty else { throw APIError.unavailable }
        try removeMemberResults.removeFirst().get()
    }
    func friendRelationship(peerUID: Int32) async throws -> FriendRelationshipResponse {
        guard let shareFriendRelationship else { throw APIError.unavailable }
        return shareFriendRelationship
    }
    func getMessage(chatID: String, messageID: MessageID) async throws -> MessageResponse {
        readTargetLookups.append(messageID)
        if let notificationMessageError { throw notificationMessageError }
        guard let notificationMessage, notificationMessage.chatId == chatID,
            notificationMessage.id == messageID
        else { throw APIError.unavailable }
        return notificationMessage
    }

    func recordedReadTargetLookups() -> [MessageID] { readTargetLookups }

    func getReactionDetails(chatID: String, messageID: MessageID) async throws
        -> ReactionDetailResponse
    {
        throw APIError.unavailable
    }
    func deleteMessage(chatID: String, messageID: MessageID) async throws {
        guard !deleteResults.isEmpty else { throw APIError.unavailable }
        try deleteResults.removeFirst().get()
    }
    func bulkDeleteMessages(chatID: String, body: BulkDeleteMessagesBody) async throws
        -> BulkDeletedPayload
    {
        bulkDeleteIDs.append(body.messageIds)
        guard !bulkDeleteResults.isEmpty else { throw APIError.unavailable }
        return try bulkDeleteResults.removeFirst().get()
    }
    func archiveChat(chatID: String) async throws {
        guard !archiveResults.isEmpty else { throw APIError.unavailable }
        try archiveResults.removeFirst().get()
    }
    func setThreadMuted(chatID: String, threadID: String, muted: Bool) async throws {
        guard chatID == "chat", threadID == "1", muted else { throw APIError.unavailable }
    }
    func archiveThread(chatID: String, threadID: String) async throws {
        guard !archiveResults.isEmpty else { throw APIError.unavailable }
        try archiveResults.removeFirst().get()
    }
    func unarchiveChat(chatID: String) async throws {
        guard !archiveResults.isEmpty else { throw APIError.unavailable }
        try archiveResults.removeFirst().get()
    }
    func unarchiveThread(chatID: String, threadID: String) async throws {
        guard !archiveResults.isEmpty else { throw APIError.unavailable }
        try archiveResults.removeFirst().get()
    }
    func updateChatNotificationSetting(chatID: String, request: UpdateNotificationSettingRequest)
        async throws -> ChatNotificationSettingResponse
    {
        guard !notificationResults.isEmpty else { throw APIError.unavailable }
        return try notificationResults.removeFirst().get()
    }
    func markChatRead(chatID: String, messageID: MessageID) async throws -> ReadStateResponse {
        try await markRead(chatID: chatID, threadID: nil, messageID: messageID)
    }
    func markChatUnread(chatID: String) async throws -> ReadStateResponse {
        guard !unreadResults.isEmpty else { throw APIError.unavailable }
        return try unreadResults.removeFirst().get()
    }
    func markThreadRead(chatID: String, threadID: String, messageID: MessageID) async throws
        -> ReadStateResponse
    {
        try await markRead(chatID: chatID, threadID: threadID, messageID: messageID)
    }

    private func markRead(chatID: String, threadID: String?, messageID: MessageID) async throws
        -> ReadStateResponse
    {
        readRequests.append(chatID + ":" + (threadID ?? "") + ":" + messageID.description)
        if suspendNextRead {
            suspendNextRead = false
            return try await withCheckedThrowingContinuation {
                pendingReadRequest = $0
                readRequestObserver?.resume()
                readRequestObserver = nil
            }
        }
        guard !readResults.isEmpty else { throw APIError.unavailable }
        return try readResults.removeFirst().get()
    }

    func recordedReadRequests() -> [String] { readRequests }
    func suspendNextReadRequest() { suspendNextRead = true }

    func waitForReadRequest() async {
        if pendingReadRequest != nil { return }
        await withCheckedContinuation { readRequestObserver = $0 }
    }

    func resumeReadRequest(with result: Result<ReadStateResponse, Error>) {
        pendingReadRequest?.resume(with: result)
        pendingReadRequest = nil
    }
    func putReaction(chatID: String, messageID: MessageID, emoji: String) async throws {
        throw APIError.unavailable
    }
    func deleteReaction(chatID: String, messageID: MessageID, emoji: String) async throws {
        throw APIError.unavailable
    }
    private var ownedStickerPacks: [StickerPackSummary]?
    private var subscribedStickerPacks: [StickerPackSummary] = []
    private var favoriteStickers: [MessageStickerResponse] = []
    private var stickerPackSnapshots: [String: StickerPackDetailResponse] = [:]
    private var favoriteStickerRequests: [(id: String, favorite: Bool)] = []
    private var favoriteStickerContinuations: [Int: CheckedContinuation<Void, Error>] = [:]
    private var favoriteStickerObservers: [Int: CheckedContinuation<Void, Never>] = [:]
    private var messageStickerRequests:
        [(packID: String, chatID: String, messageID: MessageID, emoji: String?, name: String?)] = []
    private var messageStickerContinuations:
        [Int: CheckedContinuation<MessageStickerResponse, Error>] = [:]
    private var messageStickerObservers: [Int: CheckedContinuation<Void, Never>] = [:]
    private var stickerUploadRequests: [String] = []
    private var stickerUploadContinuation: CheckedContinuation<MessageStickerResponse, Error>?
    private var stickerUploadObserver: CheckedContinuation<Void, Never>?

    func uploadStickerToPack(
        id: String, upload: StickerUpload, emoji: String?, name: String?
    ) async throws -> MessageStickerResponse {
        stickerUploadRequests.append(id)
        return try await withCheckedThrowingContinuation {
            stickerUploadContinuation = $0
            stickerUploadObserver?.resume()
            stickerUploadObserver = nil
        }
    }

    func waitForStickerUpload() async {
        if stickerUploadContinuation != nil { return }
        await withCheckedContinuation { stickerUploadObserver = $0 }
    }

    func finishStickerUpload(_ result: Result<MessageStickerResponse, Error>) {
        stickerUploadContinuation?.resume(with: result)
        stickerUploadContinuation = nil
    }

    func recordedStickerUploadRequests() -> [String] { stickerUploadRequests }

    func setStickerLibrary(
        owned: [StickerPackSummary], subscribed: [StickerPackSummary] = [],
        favorites: [MessageStickerResponse] = []
    ) {
        ownedStickerPacks = owned
        subscribedStickerPacks = subscribed
        favoriteStickers = favorites
        stickerPackSnapshots = Dictionary(
            uniqueKeysWithValues: (owned + subscribed).map {
                ($0.id, StickerPackDetailResponse(pack: $0, stickers: []))
            })
    }

    func listOwnedStickerPacks() async throws -> [StickerPackSummary] {
        guard let ownedStickerPacks else { throw APIError.unavailable }
        return ownedStickerPacks
    }
    func listSubscribedStickerPacks() async throws -> [StickerPackSummary] {
        guard ownedStickerPacks != nil else { throw APIError.unavailable }
        return subscribedStickerPacks
    }
    func listFavoriteStickers() async throws -> [MessageStickerResponse] {
        guard ownedStickerPacks != nil else { throw APIError.unavailable }
        return favoriteStickers
    }
    func getSticker(id: String) async throws -> StickerDetailResponse { throw APIError.unavailable }
    func getStickerPack(id: String) async throws -> StickerPackDetailResponse {
        guard let detail = stickerPackSnapshots[id] else { throw APIError.unavailable }
        return detail
    }
    func setStickerFavorite(id: String, favorite: Bool) async throws {
        let index = favoriteStickerRequests.count
        favoriteStickerRequests.append((id, favorite))
        try await withCheckedThrowingContinuation { continuation in
            favoriteStickerContinuations[index] = continuation
            for count in favoriteStickerObservers.keys.filter({
                $0 <= favoriteStickerRequests.count
            }) {
                favoriteStickerObservers.removeValue(forKey: count)?.resume()
            }
        }
    }

    func waitForFavoriteStickerRequests(_ count: Int) async {
        if favoriteStickerRequests.count >= count { return }
        await withCheckedContinuation { favoriteStickerObservers[count] = $0 }
    }

    func finishFavoriteSticker(_ index: Int, with result: Result<Void, Error>) {
        favoriteStickerContinuations.removeValue(forKey: index)?.resume(with: result)
    }

    func recordedFavoriteStickerRequests() -> [(id: String, favorite: Bool)] {
        favoriteStickerRequests
    }

    func createStickerFromMessage(
        packID: String, chatID: String, messageID: MessageID, emoji: String?, name: String?
    ) async throws -> MessageStickerResponse {
        let index = messageStickerRequests.count
        messageStickerRequests.append((packID, chatID, messageID, emoji, name))
        return try await withCheckedThrowingContinuation { continuation in
            messageStickerContinuations[index] = continuation
            for count in messageStickerObservers.keys.filter({ $0 <= messageStickerRequests.count })
            {
                messageStickerObservers.removeValue(forKey: count)?.resume()
            }
        }
    }

    func waitForMessageStickerRequests(_ count: Int) async {
        if messageStickerRequests.count >= count { return }
        await withCheckedContinuation { messageStickerObservers[count] = $0 }
    }

    func finishMessageSticker(_ index: Int, with result: Result<MessageStickerResponse, Error>) {
        if case .success(let sticker) = result,
            let detail = stickerPackSnapshots[messageStickerRequests[index].packID]
        {
            stickerPackSnapshots[detail.pack.id] = StickerPackDetailResponse(
                pack: detail.pack, stickers: detail.stickers + [sticker])
        }
        messageStickerContinuations.removeValue(forKey: index)?.resume(with: result)
    }

    func recordedMessageStickerRequests()
        -> [(packID: String, chatID: String, messageID: MessageID, emoji: String?, name: String?)]
    {
        messageStickerRequests
    }
    func setStickerPackSubscription(id: String, subscribed: Bool) async throws {
        throw APIError.unavailable
    }
    private var createdStickerPack: StickerPackSummary?

    func setCreatedStickerPack(_ pack: StickerPackSummary) { createdStickerPack = pack }

    func createStickerPack(name: String, description: String?) async throws -> StickerPackSummary {
        guard let pack = createdStickerPack else { throw APIError.unavailable }
        createdStickerPack = nil
        ownedStickerPacks = (ownedStickerPacks ?? []) + [pack]
        stickerPackSnapshots[pack.id] = StickerPackDetailResponse(pack: pack, stickers: [])
        return pack
    }
    func updateStickerPack(
        id: String, name: String?, description: String?, visibility: StickerPackVisibility?
    ) async throws
        -> StickerPackSummary
    { throw APIError.unavailable }
    func deleteStickerPack(id: String) async throws { throw APIError.unavailable }
    func removeStickerFromPack(id: String, stickerID: String) async throws {
        throw APIError.unavailable
    }
    func updateStickerPackOrder(_ order: [StickerPackOrderUpdate]) async throws {
        throw APIError.unavailable
    }
    func listThreads(query: ListThreadsQuery) async throws -> ListThreadsResponse {
        threadQueries.append(query)
        if query.archived == true {
            guard !archivedThreadResults.isEmpty else { return .init(threads: []) }
            return try archivedThreadResults.removeFirst().get()
        }
        guard !threadResults.isEmpty else { return .init(threads: []) }
        return try threadResults.removeFirst().get()
    }
    func recordedThreadQueries() -> [ListThreadsQuery] { threadQueries }
    func sendThreadMessage(chatID: String, threadID: String, body: CreateMessageBody) async throws
        -> MessageResponse
    {
        sentMessageRequests.append((chatID, body))
        throw sendMessageFailure
    }

    private var differenceResults: [Result<ConversationDifference, Error>] = []
    private var differenceCursors: [String?] = []
    private var holdsDifference = false
    private var pendingDifference: CheckedContinuation<ConversationDifference, Error>?
    private var differenceObserver: CheckedContinuation<Void, Never>?

    func setDifferenceResults(_ results: [Result<ConversationDifference, Error>]) {
        differenceResults = results
    }

    func holdNextDifferenceRequest() { holdsDifference = true }

    func recordedDifferenceCursors() -> [String?] { differenceCursors }

    func waitForDifferenceRequest() async {
        if pendingDifference != nil { return }
        await withCheckedContinuation { differenceObserver = $0 }
    }

    func resumeDifferenceRequest(with result: Result<ConversationDifference, Error>) {
        let continuation = pendingDifference
        pendingDifference = nil
        continuation?.resume(with: result)
    }

    func conversationDifference(cursor: String?) async throws -> ConversationDifference {
        differenceCursors.append(cursor)
        if holdsDifference {
            holdsDifference = false
            return try await withCheckedThrowingContinuation {
                pendingDifference = $0
                differenceObserver?.resume()
                differenceObserver = nil
            }
        }
        guard !differenceResults.isEmpty else {
            throw APIError.http(status: 404, body: Data())
        }
        return try differenceResults.removeFirst().get()
    }

    private var entryResults: [Result<ConversationEntries, Error>] = []
    private(set) var entrySelections: [[ConversationRef]] = []

    func setEntryResults(_ results: [Result<ConversationEntries, Error>]) {
        entryResults = results
    }

    func getEntries(conversations: [ConversationRef]) async throws -> ConversationEntries {
        entrySelections.append(conversations)
        guard !entryResults.isEmpty else { throw APIError.unavailable }
        return try entryResults.removeFirst().get()
    }

    private var unreadState: UnreadState?
    private var unreadProgress: AdvanceReadResponse?
    private(set) var advanceUnreadRequests: [(scope: ConversationRef, target: MessageID)] = []

    func configureUnread(state: UnreadState, progress: AdvanceReadResponse) {
        unreadState = state
        unreadProgress = progress
    }

    func getUnreadSnapshot(limit: Int?, after: ConversationRef?) async throws
        -> UnreadSnapshotResponse
    {
        guard let unreadState else { throw APIError.unavailable }
        return .init(
            sharedRevision: 1, personalRevision: 1, complete: true, collections: [],
            contributions: [unreadState])
    }

    func getUnreadStates(conversations: [ConversationRef]) async throws -> UnreadStatesResponse {
        guard let unreadState else { throw APIError.unavailable }
        return .init(
            sharedRevision: 1, personalRevision: 1,
            states: conversations.contains(unreadState.conversation) ? [unreadState] : [])
    }

    func advanceRead(conversation: ConversationRef, messageID: MessageID) async throws
        -> AdvanceReadResponse
    {
        advanceUnreadRequests.append((conversation, messageID))
        guard let unreadProgress else { throw APIError.unavailable }
        return unreadProgress
    }

    func listChats(query: ListChatsQuery) async throws -> ListChatsResponse {
        chatQueries.append(query)
        if let chatID = query.chatId, let chat = policyTargetedChats[chatID] {
            return .init(chats: chat.archived == (query.archived ?? false) ? [chat] : [])
        }
        if query.archived == true ? suspendArchivedChatRequests : suspendChatRequests {
            chatRequestObserver?.resume()
            chatRequestObserver = nil
            return try await withCheckedThrowingContinuation { pendingChatRequest = $0 }
        }

        if query.archived == true {
            guard !archivedChatResults.isEmpty else { return .init(chats: []) }
            return try archivedChatResults.removeFirst().get()
        }
        guard !chatResults.isEmpty else { throw APIError.unavailable }
        return try chatResults.removeFirst().get()
    }

    func recordedChatQueries() -> [ListChatsQuery] { chatQueries }

    func listMessages(chatID: String, query: ListMessagesQuery) async throws -> ListMessagesResponse
    {
        messageChatIDs.append(chatID)
        if let page = policyMessagePages[.init(chatID: chatID, threadID: query.threadID)] {
            return page
        }
        guard var results = messageResults[chatID], !results.isEmpty else {
            throw APIError.unavailable
        }
        let result = results.removeFirst()
        messageResults[chatID] = results
        return try result.get()
    }

    func sendMessage(chatID: String, body: CreateMessageBody) async throws -> MessageResponse {
        sentMessageRequests.append((chatID, body))
        throw sendMessageFailure
    }

    func waitForChatRequest() async {
        if pendingChatRequest != nil { return }
        await withCheckedContinuation { chatRequestObserver = $0 }
    }

    func resumeChatRequest(with result: Result<ListChatsResponse, Error>) {
        switch result {
        case .success(let response): pendingChatRequest?.resume(returning: response)
        case .failure(let error): pendingChatRequest?.resume(throwing: error)
        }
        pendingChatRequest = nil
    }
}

extension ChatStoreTests {
    func testConversationListPullRefreshIgnoresShortCancelledAndConcurrentPulls() {
        let scroll = ConversationListScrollScope()
        var refreshes = 0
        scroll.onRefresh = { refreshes += 1 }
        scroll.beginGesture()
        scroll.didScroll(offset: -36)
        scroll.endGesture()
        XCTAssertEqual(refreshes, 0)

        scroll.beginGesture()
        scroll.didScroll(offset: -150)
        scroll.endGesture(cancelled: true)
        XCTAssertEqual(refreshes, 0)

        scroll.beginGesture()
        scroll.didScroll(offset: -120)
        scroll.endGesture()
        XCTAssertEqual(refreshes, 1)
        scroll.isRefreshing = true
        scroll.beginGesture()
        scroll.didScroll(offset: -180)
        scroll.endGesture()
        XCTAssertEqual(refreshes, 1)
    }
}
