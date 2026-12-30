import Foundation
import XCTest

@testable import ChahuaAPI

final class ChahuaAPITests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        StubURLProtocol.responseHeaders = [:]
        super.tearDown()
    }

    func testHTTPDiagnosticsRedactSecretsAndCaptureAttemptOutcomes() async throws {
        let events = Recorder<String>()
        let chatID = "private-chat"
        let threadID = "private-thread"
        let messageID = MessageID(9_007_199_254_740_993)
        let root = "/private-base/chats/\(chatID)"
        let baseURL = URL(string: "https://private-host.example/private-base")!
        let refreshedToken = "private-refreshed-token"
        StubURLProtocol.responseHeaders = ["X-Private-Response": "private-response-header"]
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/private-base/auth/refresh":
                return (200, #"{"token":"\#(refreshedToken)"}"#)
            case root + "/messages":
                let authorization = request.value(forHTTPHeaderField: "Authorization")
                return authorization == "Bearer \(refreshedToken)"
                    ? (200, #"{"messages":[]}"#) : (401, "private-unauthorized-body")
            case root + "/threads/\(threadID)/messages":
                return (429, "private-rate-limit-body")
            case root + "/threads/\(threadID)/read":
                return (200, #"{"unreadCount":"private-invalid-value"}"#)
            case root + "/read":
                throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "private-error"])
            case root + "/threads/\(threadID)/read-state":
                throw URLError(.cancelled)
            default:
                return (404, "")
            }
        }
        let client = ChahuaClient(
            configuration: .init(baseURL: baseURL, userAgent: "private-user-agent"),
            token: "private-original-token", session: testSession(),
            onHTTPEvent: { events.append($0) })

        _ = try await client.listMessages(
            chatID: chatID, query: .init(around: messageID, threadID: threadID))
        _ = try await client.listMessages(chatID: chatID)
        do {
            _ = try await client.sendThreadMessage(
                chatID: chatID, threadID: threadID,
                body: .init(
                    messageType: .text, clientGeneratedId: "private-client-id",
                    message: "private-request-body"))
            XCTFail("Expected an HTTP failure")
        } catch APIError.http(let status, _) {
            XCTAssertEqual(status, 429)
        }
        do {
            _ = try await client.markThreadRead(
                chatID: chatID, threadID: threadID, messageID: messageID)
            XCTFail("Expected a decoding failure")
        } catch APIError.decoding(let status, _) {
            XCTAssertEqual(status, 200)
        }
        do {
            _ = try await client.markChatRead(chatID: chatID, messageID: messageID)
            XCTFail("Expected a transport failure")
        } catch APIError.transport(let error) {
            XCTAssertEqual(error.code, .timedOut)
        }
        do {
            _ = try await client.threadReadState(chatID: chatID, threadID: threadID)
            XCTFail("Expected cancellation")
        } catch is CancellationError {}

        let captured = events.values
        let text = captured.joined(separator: "\n")
        for secret in ["private-", messageID.description, "around=", "threadId=", "unreadCount"] {
            XCTAssertFalse(text.contains(secret), "HTTP diagnostics contained \(secret)")
        }
        XCTAssertEqual(captured.filter { $0.contains(" duration_ms=") }.count, 8)
        let outcomes = captured.map { event in
            guard let duration = event.range(of: " duration_ms=") else { return event }
            XCTAssertGreaterThanOrEqual(Int64(event[duration.upperBound...]) ?? -1, 0)
            return String(event[..<duration.lowerBound])
        }
        XCTAssertEqual(
            outcomes,
            [
                "GET /chats/{chatID}/messages (thread page) status=401",
                "POST /auth/refresh status=200",
                "GET /chats/{chatID}/messages (thread page) status=200",
                "GET /chats/{chatID}/messages status=200",
                "POST /chats/{chatID}/threads/{threadID}/messages status=429",
                "POST /chats/{chatID}/threads/{threadID}/read status=200",
                "POST /chats/{chatID}/threads/{threadID}/read outcome=decode_failure status=200",
                "POST /chats/{chatID}/read outcome=transport_error code=\(URLError.Code.timedOut.rawValue)",
                "GET /chats/{chatID}/threads/{threadID}/read-state outcome=cancelled",
            ])
    }

    func testPinEndpointsKeepMainAndThreadCollectionsSeparate() async throws {
        let requests = RequestRecorder()
        let rootID = "9007199254740993"
        let messageID = try XCTUnwrap(MessageID(rootID))
        let message = MessageResponse(
            id: messageID, chatId: "chat", clientGeneratedId: "client", messageType: .text,
            sender: User(uid: 1, gender: 0, name: nil, avatarUrl: nil, userGroup: nil),
            createdAt: Date(timeIntervalSince1970: 1), message: "root")
        let messageJSON = String(decoding: try JSONCoding.encoder.encode(message), as: UTF8.self)
        StubURLProtocol.handler = { request in
            requests.append(request)
            if request.httpMethod == "DELETE" { return (204, "") }
            let threadField =
                request.url?.path.contains("/threads/") == true
                ? #""threadRootId":"\#(rootID)","# : ""
            let pin = """
                {"id":"pin","chatId":"chat",\(threadField)"message":\(messageJSON),
                 "pinnedBy":1,"pinnedAt":"2026-01-01T00:00:00Z"}
                """
            return request.httpMethod == "GET" ? (200, #"{"pins":[\#(pin)]}"#) : (201, pin)
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let threadIDs: [String?] = [nil, rootID]
        for threadID in threadIDs {
            let list = try await client.listPins(chatID: "chat", threadID: threadID)
            let created = try await client.createPin(
                chatID: "chat", threadID: threadID, messageID: messageID)
            try await client.deletePin(chatID: "chat", threadID: threadID, pinID: created.id)
            XCTAssertEqual(list.pins.first?.threadRootId, threadID)
            XCTAssertEqual(created.threadRootId, threadID)
            XCTAssertEqual(created.message.id, messageID)
        }
        let mainPath = "/chats/chat/pins"
        let threadPath = "/chats/chat/threads/\(rootID)/pins"
        XCTAssertEqual(
            requests.values.map { $0.url?.path },
            [mainPath, mainPath, mainPath + "/pin", threadPath, threadPath, threadPath + "/pin"])
        XCTAssertEqual(
            requests.values.map(\.httpMethod), ["GET", "POST", "DELETE", "GET", "POST", "DELETE"])
        XCTAssertTrue(requests.values.allSatisfy { $0.url?.query == nil })
        for request in requests.values where request.httpMethod == "POST" {
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: requestBody(request)) as? [String: String])
            XCTAssertEqual(body, ["messageId": rootID])
        }
    }

    func testConversationDifferenceUsesOpaqueCursorAndRequiresNativeFields() async throws {
        let requests = RequestRecorder()
        let body = """
            {"cursor":"next","complete":false,"reset":null,
             "chatSettings":{"showMembershipMessages":false,"showUnreadMessageCount":true},
             "notificationSettings":{"muteGroupChatsByDefault":true,"muteDirectChatsByDefault":false},
             "sharedRevision":"9007199254740993","personalRevision":"9223372036854775807",
             "chats":[],"threads":[],
             "unreadStates":[{"chatId":"123","category":"dm","archived":false,"muted":false,
               "lastReadMessageId":"9007199254740997","reactionsReadAt":null,"unreadMessageCount":3,
               "hasUnreadMention":false,"hasUnreadReaction":true,"peerLastReadMessageId":null}],
             "removed":[{"chatId":"9007199254740993","threadId":"9007199254740995"}]}
            """
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (200, body)
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let page = try await client.conversationDifference(cursor: nil)
        _ = try await client.conversationDifference(cursor: "opaque+/=?")
        XCTAssertNil(page.reset)
        XCTAssertEqual(page.sharedRevision, 9_007_199_254_740_993)
        XCTAssertEqual(page.personalRevision, .max)
        XCTAssertEqual(
            page.unreadStates.first?.state.lastReadMessageId, MessageID(9_007_199_254_740_997))
        XCTAssertEqual(page.unreadStates.first?.state.readState.unreadReactions, 1)
        XCTAssertNil(page.unreadStates.first?.peerLastReadMessageId)
        XCTAssertEqual(page.removed.first?.threadId?.description, "9007199254740995")
        XCTAssertTrue(page.notificationSettings.muteGroupChatsByDefault)
        XCTAssertEqual(requests.values.map(\.httpMethod), ["GET", "GET"])
        XCTAssertTrue(requests.values.allSatisfy { $0.url?.path == "/chats/difference" })
        XCTAssertNil(requests.values[0].url?.query)
        let query = URLComponents(url: requests.values[1].url!, resolvingAgainstBaseURL: false)?
            .queryItems
        XCTAssertEqual(query, [URLQueryItem(name: "cursor", value: "opaque+/=?")])
        for (field, replacement) in [
            (
                #""notificationSettings":{"muteGroupChatsByDefault":true,"muteDirectChatsByDefault":false},"#,
                ""
            ),
            (#","peerLastReadMessageId":null"#, ""),
            (#""sharedRevision":"9007199254740993""#, #""sharedRevision":9007199254740993"#),
            (#""unreadStates":"#, #""latestMessages":"#),
        ] {
            let malformed = body.replacingOccurrences(of: field, with: replacement)
            XCTAssertThrowsError(
                try JSONCoding.decoder.decode(
                    ConversationDifference.self, from: Data(malformed.utf8)))
        }
    }

    func testGetEntriesPostsSelectionAndDecodesFlattenedEntryWithFullMessage() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (
                200,
                """
                {"sharedRevision":"3","personalRevision":"8","threads":[],
                 "removed":[{"chatId":"99","threadId":"9223372036854775807"}],
                 "chats":[{"chatId":"50","category":"dm","kind":"dm","name":"Ada","avatar":null,
                   "membershipMessagePolicy":{"visibility":"nobody","canView":false},
                   "archived":true,"muted":false,"lastReadMessageId":null,"reactionsReadAt":null,
                   "unreadMessageCount":0,"hasUnreadMention":false,"hasUnreadReaction":false,
                   "peerLastReadMessageId":null,"lastMessageAt":"2026-05-03T23:11:22Z",
                   "lastMessage":{"chatId":"50","id":"90","clientGeneratedId":"inline",
                     "sender":{"uid":7,"gender":0},"createdAt":"2026-05-03T23:11:22Z",
                     "isEdited":false,"isDeleted":false,"hasAttachments":false,
                     "attachments":[],"reactions":[],"message":"offline body"}}]}
                """
            )
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let keys = [
            ConversationRef(chatId: "50"),
            .init(chatId: "99", threadId: MessageID(UInt64(Int64.max))),
        ]
        let result = try await client.getEntries(conversations: keys)
        let request = try XCTUnwrap(requests.values.first)
        XCTAssertEqual(request.url?.path, "/chats/entries")
        XCTAssertEqual(request.httpMethod, "POST")
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(request))
                as? [String: [[String: String]]])
        XCTAssertEqual(
            json,
            [
                "conversations": [
                    ["chatId": "50"], ["chatId": "99", "threadId": "9223372036854775807"],
                ]
            ])
        let chat = try XCTUnwrap(result.chats.first)
        XCTAssertEqual(chat.lastMessage?.clientGeneratedId, "inline")
        XCTAssertEqual(chat.listItem.lastMessage?.message, "offline body")
        XCTAssertTrue(chat.listItem.archived)
        XCTAssertEqual(result.removed, [keys[1]])
    }

    func testUnreadSnapshotPostsExclusiveBoundaryAndDecodesFirstAndLaterPages() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            if requests.values.count == 1 {
                return (
                    200,
                    """
                    {"sharedRevision":"9007199254740993","personalRevision":"9007199254740994",
                     "complete":false,"nextAfter":{"chatId":"42","threadId":"9223372036854775807"},
                     "collections":[{"category":"thread","archived":true,"muted":false,
                       "unreadMessageCount":0,"unreadConversationCount":0,
                       "badgeConversationCount":1,"hasUnreadMention":false,"hasUnreadReaction":true}],
                     "contributions":[{"chatId":"42","threadId":"9223372036854775807",
                       "category":"thread","archived":true,"muted":false,"subscribed":true,
                       "lastReadMessageId":null,"reactionsReadAt":null,"unreadMessageCount":0,
                       "hasUnreadMention":false,"hasUnreadReaction":true}]}
                    """
                )
            }
            return (
                200,
                """
                {"sharedRevision":"9007199254740995","personalRevision":"9007199254740996",
                 "complete":true,"contributions":[]}
                """
            )
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let first = try await client.getUnreadSnapshot(limit: nil, after: nil)
        let boundary = try XCTUnwrap(first.nextAfter)
        let last = try await client.getUnreadSnapshot(limit: 20, after: boundary)
        XCTAssertFalse(first.complete)
        XCTAssertEqual(first.sharedRevision, 9_007_199_254_740_993)
        XCTAssertEqual(first.personalRevision, 9_007_199_254_740_994)
        XCTAssertEqual(first.collections?.first?.badgeConversationCount, 1)
        XCTAssertEqual(first.collections?.first?.unreadConversationCount, 0)
        XCTAssertEqual(first.contributions.first?.conversation, boundary)
        XCTAssertEqual(first.contributions.first?.subscribed, true)
        XCTAssertEqual(first.contributions.first?.hasUnreadReaction, true)
        XCTAssertNil(first.contributions.first?.lastReadMessageId)
        XCTAssertTrue(last.complete)
        XCTAssertNil(last.nextAfter)
        XCTAssertNil(last.collections)
        XCTAssertEqual(last.contributions, [])
        XCTAssertEqual(requests.values.map(\.httpMethod), ["POST", "POST"])
        XCTAssertEqual(
            requests.values.map { $0.url?.path },
            ["/chats/unread-snapshot", "/chats/unread-snapshot"])
        let bodies = try requests.values.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody($0)) as? [String: Any])
        }
        XCTAssertTrue(bodies[0].isEmpty)
        XCTAssertEqual(bodies[1]["limit"] as? Int, 20)
        XCTAssertEqual(
            bodies[1]["after"] as? [String: String],
            ["chatId": "42", "threadId": "9223372036854775807"])
    }

    func testSelectiveUnreadStatesAndAdvanceReadPostDistinctWireShapes() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            switch request.url?.path {
            case "/chats/unread-states":
                return (
                    200,
                    """
                    {"sharedRevision":"3","personalRevision":"9007199254740993","states":[
                      {"chatId":"42","category":"dm","archived":false,"muted":true,
                       "muteOverride":false,"mutedUntil":"2026-07-01T00:00:00Z",
                       "lastReadMessageId":"9007199254740993","reactionsReadAt":null,
                       "unreadMessageCount":0,"hasUnreadMention":false,"hasUnreadReaction":false}]}
                    """
                )
            case "/chats/advance-read":
                return (
                    200,
                    """
                    {"lastReadMessageId":"9223372036854775807","caughtUp":false,
                     "personalRevision":"9007199254740995"}
                    """
                )
            default: return (404, "")
            }
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let main = ConversationRef(chatId: "42")
        let thread = ConversationRef(chatId: "99", threadId: MessageID(9_007_199_254_740_993))
        let states = try await client.getUnreadStates(conversations: [main, thread])
        let progress = try await client.advanceRead(
            conversation: thread, messageID: MessageID(9_007_199_254_740_994))

        XCTAssertEqual(requests.values.map(\.httpMethod), ["POST", "POST"])
        XCTAssertTrue(
            requests.values.allSatisfy {
                $0.value(forHTTPHeaderField: "Authorization") == "Bearer candidate"
            })
        let selection = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(requests.values[0]))
                as? [String: [[String: String]]])
        XCTAssertEqual(
            selection,
            [
                "conversations": [
                    ["chatId": "42"], ["chatId": "99", "threadId": "9007199254740993"],
                ]
            ])
        let advance = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(requests.values[1])) as? [String: String]
        )
        XCTAssertEqual(
            advance,
            [
                "chatId": "99", "threadId": "9007199254740993", "messageId": "9007199254740994",
            ])
        XCTAssertEqual(states.states.map(\.conversation), [main])
        XCTAssertEqual(states.states.first?.unreadMessageCount, 0)
        XCTAssertEqual(states.states.first?.muteOverride, false)
        XCTAssertNotNil(states.states.first?.mutedUntil)
        XCTAssertEqual(states.personalRevision, 9_007_199_254_740_993)
        XCTAssertEqual(progress.lastReadMessageId, MessageID(UInt64(Int64.max)))
        XCTAssertFalse(progress.caughtUp)
        XCTAssertEqual(progress.personalRevision, 9_007_199_254_740_995)
    }

    func testCreateRequestRoundTripsOmittedAttachmentIDsAndRejectsMalformedSelections() throws {
        let original = CreateMessageBody(
            messageType: .text, clientGeneratedId: "frozen", message: "text",
            replyToId: MessageID(9))
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(CreateMessageBody.self, from: data), original)
        for value in ["null", #""not-an-array""#, "42", "[1]", "{}"] {
            let malformed = """
                {"messageType":"text","clientGeneratedId":"frozen","message":"text","attachmentIds":\(value)}
                """
            XCTAssertThrowsError(
                try JSONDecoder().decode(CreateMessageBody.self, from: Data(malformed.utf8)))
        }
    }

    func testMessageUpdateAlwaysEncodesCompleteEmptyOrOrderedAttachmentSelection()
        async throws
    {
        let requests = RequestRecorder()
        let message = MessageResponse(
            id: MessageID(7), chatId: "chat", clientGeneratedId: "client",
            messageType: .text,
            sender: User(uid: 1, gender: 0, name: nil, avatarUrl: nil, userGroup: nil),
            createdAt: Date(timeIntervalSince1970: 1), message: "edited")
        let response = String(decoding: try JSONCoding.encoder.encode(message), as: UTF8.self)
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (200, response)
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        for body in [
            UpdateMessageBody(message: "caption only", attachmentIds: ["first", "second"]),
            UpdateMessageBody(message: "remove media", attachmentIds: []),
            UpdateMessageBody(message: "reorder", attachmentIds: ["second", "first"]),
        ] {
            _ = try await client.updateMessage(chatID: "chat", messageID: MessageID(7), body: body)
        }
        let bodies = try requests.values.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody($0)) as? [String: Any])
        }
        XCTAssertEqual(requests.values.map(\.httpMethod), ["PATCH", "PATCH", "PATCH"])
        XCTAssertTrue(requests.values.allSatisfy { $0.url?.path == "/chats/chat/messages/7" })
        XCTAssertEqual(bodies[0]["attachmentIds"] as? [String], ["first", "second"])
        XCTAssertEqual(bodies[0]["message"] as? String, "caption only")
        XCTAssertEqual(bodies[1]["attachmentIds"] as? [String], [])
        XCTAssertEqual(bodies[2]["attachmentIds"] as? [String], ["second", "first"])
    }

    func testForwardingRoutesPreserveSourceIDsThreadAndPlaceholderConsent() async throws {
        let requests = RequestRecorder()
        let sourceID = MessageID(9_007_199_254_740_993)
        let sender = User(uid: 1, gender: 0, name: nil, avatarUrl: nil, userGroup: nil)
        let message = MessageResponse(
            id: sourceID, chatId: "destination", clientGeneratedId: "stable-key",
            messageType: .placeholder, sender: sender, createdAt: Date(timeIntervalSince1970: 1),
            message: "pendingAudio")
        let response = String(decoding: try JSONCoding.encoder.encode(message), as: UTF8.self)
        let details = String(
            decoding: try JSONCoding.encoder.encode(
                ForwardedMessagesResponse(total: 0, messages: [])),
            as: UTF8.self)
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (200, request.httpMethod == "POST" ? response : details)
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let single = try await client.forwardMessage(
            chatID: "destination", messageID: sourceID,
            body: ForwardMessageBody(
                sourceChatId: "source", clientGeneratedId: "stable-key", threadId: "thread",
                allowPlaceholders: true))
        XCTAssertEqual(single.messageType, .placeholder)
        _ = try await client.forwardMessages(
            chatID: "destination",
            body: ForwardMessagesBody(
                sourceChatId: "source", messageIds: [sourceID, MessageID(4)],
                clientGeneratedId: "merged-key"))
        _ = try await client.getForwardedMessages(chatID: "destination", messageID: sourceID)
        _ = try await client.getForwardedMessages(
            chatID: "destination", messageID: sourceID, bundleID: "child")
        _ = try await client.getSavedForwardedMessages(savedMessageID: "saved")
        _ = try await client.getSavedForwardedMessages(savedMessageID: "saved", bundleID: "child")
        XCTAssertEqual(
            requests.values.map { $0.url?.path },
            [
                "/chats/destination/messages/9007199254740993/forward",
                "/chats/destination/messages/forward",
                "/chats/destination/messages/9007199254740993/forwarded-messages",
                "/chats/destination/messages/9007199254740993/forwarded-bundles/child/messages",
                "/saved-messages/saved/forwarded-messages",
                "/saved-messages/saved/forwarded-bundles/child/messages",
            ])
        let singleBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(requests.values[0])) as? [String: Any])
        XCTAssertEqual(singleBody["sourceChatId"] as? String, "source")
        XCTAssertEqual(singleBody["clientGeneratedId"] as? String, "stable-key")
        XCTAssertEqual(singleBody["threadId"] as? String, "thread")
        XCTAssertEqual(singleBody["allowPlaceholders"] as? Bool, true)
        XCTAssertNil(singleBody["messageIds"])
        let mergedBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(requests.values[1])) as? [String: Any])
        XCTAssertEqual(mergedBody["messageIds"] as? [String], [sourceID.description, "4"])
        XCTAssertEqual(mergedBody["allowPlaceholders"] as? Bool, false)
        XCTAssertNil(mergedBody["threadId"])
    }

    func testActivityIDsAndAcknowledgementPreserveSnapshotBoundaryAndThreadScope() async throws {
        let requests = RequestRecorder()
        let boundary = "2026-10-20T00:00:00.123456789+00:00"
        StubURLProtocol.handler = { request in
            requests.append(request)
            switch request.url?.path {
            case "/chats/42/mentions":
                return (200, #"{"messageIds":["9007199254740995","9007199254740993"]}"#)
            case "/chats/42/reactions":
                return (200, #"{"messageIds":["9007199254740993"],"readThrough":"\#(boundary)"}"#)
            case "/chats/42/reactions/read":
                return (200, #"{"unreadReactions":2}"#)
            default: return (404, "")
            }
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let threadID = MessageID(9_007_199_254_740_991)
        let mentions = try await client.unreadMentions(chatID: "42", threadID: threadID)
        XCTAssertEqual(
            mentions.messageIds,
            [MessageID(9_007_199_254_740_995), MessageID(9_007_199_254_740_993)])
        let reactions = try await client.unreadReactions(
            chatID: "42", threadID: threadID, after: boundary)
        XCTAssertEqual(reactions.messageIds, [MessageID(9_007_199_254_740_993)])
        XCTAssertEqual(reactions.readThrough, boundary)
        let ack = try await client.acknowledgeReactions(
            chatID: "42", threadID: threadID, readThrough: reactions.readThrough)
        XCTAssertEqual(
            ack.unreadReactions, 2, "Activity arriving after the snapshot remains unread.")
        _ = try await client.unreadMentions(chatID: "42", threadID: nil)
        _ = try await client.unreadReactions(chatID: "42", threadID: nil, after: nil)
        _ = try await client.acknowledgeReactions(chatID: "42", threadID: nil, readThrough: nil)

        let recorded = requests.values
        XCTAssertEqual(recorded.map(\.httpMethod), ["GET", "GET", "POST", "GET", "GET", "POST"])
        for request in recorded {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
        }
        XCTAssertEqual(
            URLComponents(url: try XCTUnwrap(recorded[0].url), resolvingAgainstBaseURL: false)?
                .queryItems,
            [URLQueryItem(name: "threadId", value: threadID.description)])
        XCTAssertEqual(
            URLComponents(url: try XCTUnwrap(recorded[1].url), resolvingAgainstBaseURL: false)?
                .queryItems,
            [
                URLQueryItem(name: "threadId", value: threadID.description),
                URLQueryItem(name: "after", value: boundary),
            ])
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(recorded[2])) as? [String: String])
        XCTAssertEqual(body, ["threadId": threadID.description, "readThrough": boundary])
        XCTAssertNil(recorded[3].url?.query)
        XCTAssertNil(recorded[4].url?.query)
        let departure = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(recorded[5])) as? [String: String])
        XCTAssertEqual(
            departure, [:], "Departure acknowledgement deliberately has no snapshot boundary.")
    }

    func testTargetedListsAndReadStateGETsPreserveScopesAndAllCounters() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            switch request.url?.path {
            case "/chats": return (200, #"{"chats":[]}"#)
            case "/threads": return (200, #"{"threads":[]}"#)
            default:
                return (
                    200,
                    #"{"lastReadMessageId":"9007199254740993","unreadCount":3,"unreadMentions":2,"unreadReactions":5}"#
                )
            }
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let root = MessageID(9_007_199_254_740_993)
        _ = try await client.listChats(query: .init(limit: 1, archived: false, chatId: "42"))
        _ = try await client.listThreads(query: .init(limit: 1, archived: true, rootId: root))
        let chat = try await client.chatReadState(chatID: "42")
        let thread = try await client.threadReadState(chatID: "42", threadID: root.description)
        XCTAssertEqual(chat, thread)
        XCTAssertEqual(thread.lastReadMessageId, root)
        XCTAssertEqual(thread.unreadCount, 3)
        XCTAssertEqual(thread.unreadMentions, 2)
        XCTAssertEqual(thread.unreadReactions, 5)
        let recorded = requests.values
        XCTAssertEqual(recorded.map(\.httpMethod), ["GET", "GET", "GET", "GET"])
        XCTAssertEqual(
            recorded.map { $0.url?.path },
            [
                "/chats", "/threads", "/chats/42/unread",
                "/chats/42/threads/9007199254740993/read-state",
            ])
        XCTAssertEqual(
            URLComponents(url: try XCTUnwrap(recorded[0].url), resolvingAgainstBaseURL: false)?
                .queryItems,
            [
                .init(name: "limit", value: "1"), .init(name: "archived", value: "false"),
                .init(name: "chatId", value: "42"),
            ])
        XCTAssertEqual(
            URLComponents(url: try XCTUnwrap(recorded[1].url), resolvingAgainstBaseURL: false)?
                .queryItems,
            [
                .init(name: "limit", value: "1"), .init(name: "archived", value: "true"),
                .init(name: "rootId", value: root.description),
            ])
        XCTAssertNil(recorded[2].url?.query)
        XCTAssertNil(recorded[3].url?.query)
    }

    func testReadStateCountersDecodeLegacyPayloadAndPreserveServerActivity() throws {
        let legacy = try JSONCoding.decoder.decode(
            ReadStateResponse.self,
            from: Data(#"{"unreadCount":3,"lastReadMessageId":"9007199254740993"}"#.utf8))
        XCTAssertEqual(legacy.unreadMentions, 0)
        XCTAssertEqual(legacy.unreadReactions, 0)
        let current = try JSONCoding.decoder.decode(
            ReadStateResponse.self,
            from: Data(
                #"{"unreadCount":3,"unreadMentions":2,"unreadReactions":5,"lastReadMessageId":"9007199254740993"}"#
                    .utf8))
        XCTAssertEqual(current.unreadMentions, 2)
        XCTAssertEqual(current.unreadReactions, 5)
        XCTAssertEqual(current.lastReadMessageId, legacy.lastReadMessageId)
        XCTAssertEqual(
            try JSONCoding.decoder.decode(
                ReadStateResponse.self, from: JSONCoding.encoder.encode(current)), current)
    }

    func testAuthenticateInstallsValidatedTokenForLaterRequests() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            guard request.url?.path == "/users/me" else { return (404, "") }
            return (
                200,
                #"{"uid":1,"username":"fixture","gender":0,"stickerPackOrder":[],"permissions":[],"avatarUrl":null}"#
            )
        }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            session: testSession()
        )

        _ = try await client.authenticate(candidateJWT: "candidate")
        _ = try await client.me()

        let recorded = requests.values
        XCTAssertEqual(recorded.map { $0.url?.path }, ["/users/me", "/users/me"])
        XCTAssertTrue(
            recorded.allSatisfy {
                $0.value(forHTTPHeaderField: "Authorization") == "Bearer candidate"
            })
    }

    func testRequestsIncludeConfiguredAppVersion() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (
                200,
                #"{"uid":1,"username":"fixture","gender":0,"stickerPackOrder":[],"permissions":[],"avatarUrl":null}"#
            )
        }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(
                baseURL: URL(string: "https://api.example")!,
                appVersion: "ios-0.2-201"
            ),
            token: "candidate",
            session: testSession()
        )

        _ = try await client.me()

        let request = try XCTUnwrap(requests.values.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-App-Version"), "ios-0.2-201")
    }

    func testAuthenticateRejectsInvalidCandidateWithoutInstallingIt() async throws {
        StubURLProtocol.handler = { _ in (401, "") }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            session: testSession()
        )

        do {
            _ = try await client.authenticate(candidateJWT: "candidate")
            XCTFail("Expected invalid token")
        } catch APIError.invalidToken {}
    }

    func testPresenceSettingsUsesAuthenticatedRoutesAndAuthoritativeResponses() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            if request.httpMethod == "PUT" {
                return (200, #"{"visibility":"nobody"}"#)
            }
            return (200, #"{"visibility":"friends"}"#)
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())

        let settings = try await client.presenceSettings()
        XCTAssertEqual(settings, PresenceSettingsResponse(visibility: .friends))
        for visibility in PresenceVisibility.allCases {
            let saved = try await client.updatePresenceSettings(visibility: visibility)
            XCTAssertEqual(
                saved.visibility, .nobody, "Use the returned policy, not the submitted draft.")
        }

        let recorded = requests.values
        XCTAssertEqual(recorded.map(\.httpMethod), ["GET", "PUT", "PUT", "PUT"])
        XCTAssertEqual(
            recorded.map { $0.url?.path }, Array(repeating: "/me/presence-settings", count: 4))
        XCTAssertTrue(recorded.allSatisfy { $0.url?.query == nil })
        XCTAssertTrue(
            recorded.allSatisfy {
                $0.value(forHTTPHeaderField: "Authorization") == "Bearer candidate"
            })
        XCTAssertTrue(requestBody(recorded[0]).isEmpty)
        for (request, visibility) in zip(recorded.dropFirst(), PresenceVisibility.allCases) {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: requestBody(request)) as? [String: String])
            XCTAssertEqual(body, ["visibility": visibility.rawValue])
        }
    }

    func testGroupChatWriteRestrictionProfileIsBackwardCompatibleAndCopyable() throws {
        let legacy = Data(
            #"{"uid":17,"username":"Ada","gender":0,"stickerPackOrder":[],"permissions":[]}"#.utf8)
        let profile = try JSONDecoder().decode(MeResponse.self, from: legacy)
        XCTAssertNil(profile.groupChatWriteRestricted)
        for restricted in [false, true] {
            let updated = profile.withGroupChatWriteRestriction(restricted)
            let encoded = try JSONEncoder().encode(updated)
            let decoded = try JSONDecoder().decode(MeResponse.self, from: encoded)
            XCTAssertEqual(decoded.groupChatWriteRestricted, restricted)
            XCTAssertEqual(decoded.uid, profile.uid)
            XCTAssertEqual(decoded.username, profile.username)
        }
        XCTAssertNil(profile.groupChatWriteRestricted, "Copying must not mutate the original.")
    }

    func testGroupChatWriteRestrictionRequiresExactStructuredForbiddenReason() {
        let body = Data(#"{"reason":"groupChatWriteRestricted"}"#.utf8)
        XCTAssertTrue(APIError.http(status: 403, body: body).isGroupChatWriteRestricted)
        XCTAssertFalse(APIError.http(status: 400, body: body).isGroupChatWriteRestricted)
        XCTAssertFalse(
            APIError.retryableHTTP(status: 403, body: body, retryAfter: .distantPast)
                .isGroupChatWriteRestricted)
        for invalid in [
            #"{"reason":"forbidden"}"#,
            #"{"code":"groupChatWriteRestricted"}"#,
            #"{"reason":"groupChatWriteRestricted "}"#,
            #"{"reason":true}"#, #"{"reason":null}"#,
            #""groupChatWriteRestricted""#, "groupChatWriteRestricted",
        ] {
            XCTAssertFalse(
                APIError.http(status: 403, body: Data(invalid.utf8)).isGroupChatWriteRestricted,
                invalid)
        }
        XCTAssertFalse(APIError.invalidResponse(statusCode: 403).isGroupChatWriteRestricted)
    }

    func testPresenceSettingsFailuresDoNotReturnDefaultPolicy() async throws {
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())

        XCTAssertNil(
            APIError.http(status: 403, body: Data(#"{"error":"forbidden"}"#.utf8))
                .speakingRestriction)
        let restrictionBody = Data(
            #"{"code":"speakingRestricted","effectiveSpeakingMode":"repliesOnly"}"#.utf8)
        XCTAssertEqual(
            APIError.http(status: 403, body: restrictionBody).speakingRestriction, .repliesOnly)
        XCTAssertNil(APIError.http(status: 400, body: restrictionBody).speakingRestriction)
        XCTAssertNil(
            APIError.http(
                status: 403,
                body: Data(#"{"code":"forbidden","effectiveSpeakingMode":"readOnly"}"#.utf8)
            )
            .speakingRestriction)
        StubURLProtocol.handler = { _ in (403, #"{"error":"forbidden"}"#) }
        do {
            _ = try await client.updatePresenceSettings(visibility: .nobody)
            XCTFail("Expected rejected write")
        } catch APIError.http(let status, let body) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"error":"forbidden"}"#)
        }

        StubURLProtocol.handler = { _ in (401, "") }
        do {
            _ = try await client.presenceSettings()
            XCTFail("Expected invalid token")
        } catch APIError.invalidToken {}
    }

    func testPresenceSettingsRejectsUnknownOrMissingVisibility() async throws {
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        for response in [#"{"visibility":"unknown"}"#, "{}"] {
            StubURLProtocol.handler = { _ in (200, response) }
            do {
                _ = try await client.presenceSettings()
                XCTFail("Expected invalid settings to fail decoding")
            } catch APIError.decoding(let status, _) {
                XCTAssertEqual(status, 200)
            }
            do {
                _ = try await client.updatePresenceSettings(visibility: .everyone)
                XCTFail("Expected invalid saved settings to fail decoding")
            } catch APIError.decoding(let status, _) {
                XCTAssertEqual(status, 200)
            }
        }
    }

    func testReadReceiptScopesAndHiddenCursorUseAuthenticatedEndpoint() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (
                200, request.url?.query == nil ? #"{"lastReadMessageId":"9007199254740993"}"# : "{}"
            )
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())

        let root = try await client.readReceipt(chatID: "chat/opaque #1", threadID: nil)
        XCTAssertEqual(root.lastReadMessageId, MessageID(9_007_199_254_740_993))
        let thread = try await client.readReceipt(
            chatID: "chat/opaque #1", threadID: MessageID(9_007_199_254_740_991))
        XCTAssertNil(thread.lastReadMessageId)

        let recorded = requests.values
        XCTAssertEqual(recorded.map(\.httpMethod), ["GET", "GET"])
        for request in recorded {
            let components = try XCTUnwrap(
                URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            XCTAssertEqual(
                components.percentEncodedPath, "/chats/chat%2Fopaque%20%231/read-receipt")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
            XCTAssertTrue(requestBody(request).isEmpty)
        }
        XCTAssertNil(recorded[0].url?.query)
        XCTAssertEqual(recorded[1].url?.query, "threadId=9007199254740991")

        StubURLProtocol.handler = { _ in (401, "") }
        do {
            _ = try await client.readReceipt(chatID: "1", threadID: nil)
            XCTFail("Unauthorized requests must fail, not become hidden cursors.")
        } catch APIError.invalidToken {}
    }

    func testReadReceiptPrivacyPoliciesUseExactBodiesAndAuthoritativeResponses() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            if request.url?.path == "/me/read-receipt-settings" {
                return (
                    200,
                    request.httpMethod == "PUT"
                        ? #"{"visibility":"nobody"}"# : #"{"visibility":"friends"}"#
                )
            }
            return (
                200,
                request.httpMethod == "PUT"
                    ? #"{"override":"hide"}"# : #"{"override":"inherit"}"#
            )
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())

        let global = try await client.readReceiptSettings()
        XCTAssertEqual(global.visibility, .friends)
        for visibility in ReadReceiptVisibility.allCases {
            let saved = try await client.updateReadReceiptSettings(visibility: visibility)
            XCTAssertEqual(saved.visibility, .nobody)
        }
        let friend = try await client.friendReadReceiptSettings(peerUID: 42)
        XCTAssertEqual(friend.override, .inherit)
        for override in FriendReadReceiptOverride.allCases {
            let saved = try await client.updateFriendReadReceiptSettings(
                peerUID: 42, override: override)
            XCTAssertEqual(saved.override, .hide)
        }

        let recorded = requests.values
        XCTAssertEqual(
            recorded.map(\.httpMethod), ["GET", "PUT", "PUT", "GET", "PUT", "PUT", "PUT"])
        XCTAssertEqual(
            recorded.map { $0.url?.path },
            Array(repeating: "/me/read-receipt-settings", count: 3)
                + Array(repeating: "/friends/42/read-receipt-settings", count: 4))
        for request in recorded {
            XCTAssertNil(request.url?.query)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
        }
        XCTAssertTrue(requestBody(recorded[0]).isEmpty)
        XCTAssertTrue(requestBody(recorded[3]).isEmpty)
        for (request, visibility) in zip(recorded[1...2], ReadReceiptVisibility.allCases) {
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: requestBody(request)) as? [String: String])
            XCTAssertEqual(body, ["visibility": visibility.rawValue])
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        }
        for (request, override) in zip(recorded[4...6], FriendReadReceiptOverride.allCases) {
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: requestBody(request)) as? [String: String])
            XCTAssertEqual(body, ["override": override.rawValue])
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        }
    }

    func testReadReceiptPrivacyRejectsMissingUnknownAndFailedPolicies() async throws {
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        for response in ["{}", #"{"visibility":"everyone","override":"unknown"}"#] {
            StubURLProtocol.handler = { _ in (200, response) }
            do {
                _ = try await client.readReceiptSettings()
                XCTFail("A failed read must not return a default visibility.")
            } catch APIError.decoding(let status, _) { XCTAssertEqual(status, 200) }
            do {
                _ = try await client.friendReadReceiptSettings(peerUID: 42)
                XCTFail("A failed read must not return an inherited override.")
            } catch APIError.decoding(let status, _) { XCTAssertEqual(status, 200) }
            do {
                _ = try await client.updateReadReceiptSettings(visibility: .friends)
                XCTFail("A malformed save must not return the submitted visibility.")
            } catch APIError.decoding(let status, _) { XCTAssertEqual(status, 200) }
            do {
                _ = try await client.updateFriendReadReceiptSettings(peerUID: 42, override: .share)
                XCTFail("A malformed save must not return the submitted override.")
            } catch APIError.decoding(let status, _) { XCTAssertEqual(status, 200) }
        }
        StubURLProtocol.handler = { _ in (403, #"{"error":"forbidden"}"#) }
        do {
            _ = try await client.updateReadReceiptSettings(visibility: .nobody)
            XCTFail("Rejected updates must not return a policy.")
        } catch APIError.http(let status, _) { XCTAssertEqual(status, 403) }
        do {
            _ = try await client.updateFriendReadReceiptSettings(peerUID: 42, override: .hide)
            XCTFail("Rejected updates must not return a policy.")
        } catch APIError.http(let status, _) { XCTAssertEqual(status, 403) }
    }

    func testListChatsRequestsActiveChatsAndDecodesResponse() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (
                200,
                #"""
                {
                  "chats": [
                    {
                      "id": "10",
                      "name": "Engineering",
                      "avatar": "https://cdn.example/group.png",
                      "lastMessageAt": "2026-08-31T12:34:56Z",
                      "unreadCount": 3,
                      "lastReadMessageId": "99",
                      "lastMessage": {
                        "id": "100",
                        "clientGeneratedId": "client-100",
                        "createdAt": "2026-08-31T12:34:56Z",
                        "sender": {"uid": 1, "gender": 0, "name": "Ada", "avatarUrl": null, "userGroup": null},
                        "messageType": "text",
                        "attachments": [],
                        "mentions": [],
                        "isDeleted": false,
                        "message": "Ship it",
                        "sticker": null
                      },
                      "mutedUntil": null,
                      "archived": false,
                      "kind": "group",
                      "peer": null
                    },
                    {
                      "id": "11",
                      "name": null,
                      "avatar": null,
                      "lastMessageAt": null,
                      "unreadCount": 0,
                      "lastReadMessageId": null,
                      "lastMessage": null,
                      "mutedUntil": null,
                      "archived": false,
                      "kind": "dm",
                      "peer": {
                        "uid": 2,
                        "username": "Grace",
                        "avatarUrl": "https://cdn.example/grace.png",
                        "gender": 1,
                        "userGroup": {"groupId": 7, "name": "Staff", "chatGroupColor": "#111111", "chatGroupColorDark": "#eeeeee"}
                      }
                    }
                  ],
                  "nextCursor": "11"
                }
                """#
            )
        }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            token: "candidate",
            session: testSession()
        )

        let response = try await client.listChats(query: ListChatsQuery(archived: false))

        XCTAssertEqual(response.chats.map(\.id), ["10", "11"])
        XCTAssertEqual(response.chats[0].kind, .group)
        XCTAssertEqual(response.chats[0].lastMessage?.message, "Ship it")
        XCTAssertEqual(response.chats[1].kind, .dm)
        XCTAssertEqual(response.chats[1].peer?.username, "Grace")
        XCTAssertEqual(response.chats[1].peer?.userGroup?.groupId, 7)
        XCTAssertEqual(response.nextCursor, "11")
        XCTAssertEqual(response.chats[0].unreadMentions, 0)
        XCTAssertEqual(response.chats[0].unreadReactions, 0)
        var currentChat = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONCoding.encoder.encode(response.chats[0]))
                as? [String: Any])
        currentChat["unreadMentions"] = 2
        currentChat["unreadReactions"] = 5
        let withActivity = try JSONCoding.decoder.decode(
            ChatListItem.self, from: JSONSerialization.data(withJSONObject: currentChat))
        XCTAssertEqual(withActivity.unreadMentions, 2)
        XCTAssertEqual(withActivity.unreadReactions, 5)
        XCTAssertEqual(
            try JSONCoding.decoder.decode(
                ChatListItem.self, from: JSONCoding.encoder.encode(withActivity)), withActivity)

        XCTAssertEqual(requests.values.count, 1)
        let request = try XCTUnwrap(requests.values.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/chats")
        XCTAssertEqual(
            URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?
                .queryItems,
            [
                URLQueryItem(name: "archived", value: "false")
            ])
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
    }

    func testListThreadsDecodesSubscriptionsAndPreservesPaginationCursor() async throws {
        let requests = RequestRecorder()
        let cursor = "2026-09-01T01:02:03.456+00:00"
        StubURLProtocol.handler = { request in
            requests.append(request)
            // Axum decodes query strings as form data: a literal '+' becomes a space.
            var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(
                of: "+", with: "%20")
            let query = components.queryItems ?? []
            if let before = query.first(where: { $0.name == "before" }) {
                guard before.value == cursor else { return (400, "Invalid datetime cursor") }
                return (200, #"{"threads":[],"nextCursor":null}"#)
            }
            return (
                200,
                #"""
                {
                  "threads": [{
                    "chatId": "9007199254740993",
                    "chatName": "Engineering",
                    "chatAvatar": null,
                    "threadRootMessage": {
                      "id": "9007199254740994",
                      "clientGeneratedId": "root-attempt",
                      "createdAt": "2026-09-01T00:00:00Z",
                      "sender": {"uid": 1, "gender": 0, "name": "Ada"},
                      "messageType": "text",
                      "message": "Discuss the release",
                      "attachments": [],
                      "mentions": [],
                      "isDeleted": false
                    },
                    "peer": {"uid": 2, "gender": 1, "username": "Grace", "avatarUrl": null},
                    "lastReply": {
                      "id": "9007199254740995",
                      "clientGeneratedId": "reply-attempt",
                      "createdAt": "2026-09-01T01:02:03.456Z",
                      "sender": {"uid": 2, "gender": 1, "name": null},
                      "messageType": "text",
                      "message": null,
                      "attachments": [],
                      "mentions": [],
                      "isDeleted": true
                    },
                    "replyCount": 4,
                    "lastReplyAt": "2026-09-01T01:02:03.456Z",
                    "unreadCount": 2,
                    "lastReadMessageId": null,
                    "subscribedAt": "2026-09-01T00:00:00Z",
                    "archived": false
                  }],
                  "nextCursor": "2026-09-01T01:02:03.456+00:00"
                }
                """#
            )
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            token: "candidate",
            session: testSession()
        )

        let first = try await client.listThreads(
            query: ListThreadsQuery(limit: 20, archived: false))
        let thread = try XCTUnwrap(first.threads.first)
        XCTAssertEqual(thread.chatId, "9007199254740993")
        XCTAssertEqual(thread.threadRootMessage.id, MessageID(9_007_199_254_740_994))
        XCTAssertEqual(thread.threadRootMessage.message, "Discuss the release")
        XCTAssertEqual(thread.peer?.uid, 2)
        XCTAssertEqual(thread.peer?.username, "Grace")
        XCTAssertNil(thread.chatAvatar)
        XCTAssertEqual(thread.lastReply?.id, MessageID(9_007_199_254_740_995))
        XCTAssertEqual(thread.lastReply?.isDeleted, true)
        XCTAssertNil(thread.lastReply?.message)
        XCTAssertEqual(thread.replyCount, 4)
        XCTAssertEqual(thread.unreadCount, 2)
        XCTAssertEqual(thread.unreadMentions, 0)
        XCTAssertEqual(thread.unreadReactions, 0)
        XCTAssertEqual(
            thread.chatKind, .dm, "Legacy snapshots must not infer group-only attention.")
        var currentThread = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONCoding.encoder.encode(thread))
                as? [String: Any])
        currentThread["unreadMentions"] = 1
        currentThread["unreadReactions"] = 4
        currentThread["muted"] = true
        currentThread["chatKind"] = "group"
        currentThread["peer"] = NSNull()
        let withActivity = try JSONCoding.decoder.decode(
            ThreadListItem.self, from: JSONSerialization.data(withJSONObject: currentThread))
        XCTAssertEqual(withActivity.unreadMentions, 1)
        XCTAssertEqual(withActivity.unreadReactions, 4)
        XCTAssertEqual(withActivity.isMuted, true)
        XCTAssertEqual(withActivity.chatKind, .group)
        XCTAssertNil(withActivity.peer)
        XCTAssertEqual(
            try JSONCoding.decoder.decode(
                ThreadListItem.self, from: JSONCoding.encoder.encode(withActivity)), withActivity)
        XCTAssertEqual(
            thread.lastReplyAt.timeIntervalSince(thread.subscribedAt), 3723.456, accuracy: 0.0001)
        XCTAssertEqual(first.nextCursor, cursor)

        let second = try await client.listThreads(
            query: ListThreadsQuery(limit: 20, before: first.nextCursor, archived: false))
        XCTAssertEqual(second.threads, [])
        XCTAssertNil(second.nextCursor)
        XCTAssertEqual(requests.values.count, 2)
        for (index, request) in requests.values.enumerated() {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/threads")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
            let query = URLComponents(
                url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems
            var expected = [URLQueryItem(name: "limit", value: "20")]
            if index == 1 { expected.append(URLQueryItem(name: "before", value: cursor)) }
            expected.append(URLQueryItem(name: "archived", value: "false"))
            XCTAssertEqual(query, expected)
        }
    }

    func testReadReceiptsUseDistinctChatAndThreadScopesWithExactMessageIDs() async throws {
        StubURLProtocol.handler = { request in
            guard request.httpMethod == "POST",
                request.value(forHTTPHeaderField: "Authorization") == "Bearer candidate",
                let body = try? JSONSerialization.jsonObject(with: requestBody(request))
                    as? [String: String],
                body["messageId"] == "9007199254740995"
            else { return (400, "Invalid read request") }
            switch request.url?.path {
            case "/chats/chat/read":
                return (200, #"{"lastReadMessageId":"9007199254740995","unreadCount":3}"#)
            case "/chats/chat/threads/root/read":
                return (200, #"{"lastReadMessageId":"9007199254740995","unreadCount":0}"#)
            default:
                return (404, "Wrong read scope")
            }
        }
        let client = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let messageID = MessageID(9_007_199_254_740_995)
        let chat = try await client.markChatRead(chatID: "chat", messageID: messageID)
        let thread = try await client.markThreadRead(
            chatID: "chat", threadID: "root", messageID: messageID)
        XCTAssertEqual(chat, .init(lastReadMessageId: messageID, unreadCount: 3))
        XCTAssertEqual(thread, .init(lastReadMessageId: messageID, unreadCount: 0))
    }

    func testMalformedThreadReportsNestedFieldWithoutLeakingInvalidValue() async throws {
        StubURLProtocol.handler = { _ in
            (
                200,
                #"""
                {"threads":[{"chatId":"10","chatName":"private chat",
                  "threadRootMessage":{"id":"101","clientGeneratedId":"root",
                    "createdAt":"2026-09-01T00:00:00Z",
                    "sender":{"uid":1,"gender":0},
                    "messageType":{"private-invalid-value":1},"message":"private message",
                    "attachments":[],"mentions":[],"isDeleted":false},
                  "peer":null,"replyCount":0,"lastReplyAt":"2026-09-01T00:00:00Z",
                  "unreadCount":0,"subscribedAt":"2026-09-01T00:00:00Z","archived":false}]}
                """#
            )
        }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            token: "private-token", session: testSession())
        do {
            _ = try await client.listThreads(query: .init())
            XCTFail("Invalid message type shape must remain a decoding failure")
        } catch APIError.decoding(let status, let description) {
            XCTAssertEqual(status, 200)
            XCTAssertTrue(description.contains("$.threads[0].threadRootMessage.messageType"))
            XCTAssertFalse(description.contains("private"))
        }
    }

    func testThreadTimelineUsesCamelCaseThreadFilterWithoutChangingParentRoute() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (200, #"{"messages":[],"olderCursor":null,"newerCursor":null}"#)
        }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            session: testSession()
        )

        _ = try await client.listMessages(
            chatID: "10", query: ListMessagesQuery(before: MessageID(90), max: 30, threadID: "80"))
        _ = try await client.listMessages(chatID: "10")

        XCTAssertEqual(
            requests.values.map { $0.url?.path }, ["/chats/10/messages", "/chats/10/messages"])
        let threadURL = try XCTUnwrap(requests.values.first?.url)
        XCTAssertEqual(
            URLComponents(url: threadURL, resolvingAgainstBaseURL: false)?.queryItems,
            [
                URLQueryItem(name: "before", value: "90"),
                URLQueryItem(name: "max", value: "30"),
                URLQueryItem(name: "threadId", value: "80"),
            ])
        XCTAssertNil(requests.values.last?.url?.query)
    }

    func testMessageSearchEncodesQueryAndDecodesOffsetPaging() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return requests.values.count == 1
                ? (200, #"{"messages":[],"nextOffset":40}"#)
                : (200, #"{"messages":[],"nextOffset":null}"#)
        }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            session: testSession()
        )

        let first = try await client.searchMessages(
            chatID: "10",
            query: SearchMessagesQuery(q: "早上 好&x", sort: .newest, limit: 20, offset: 20))
        let last = try await client.searchMessages(
            chatID: "10", query: SearchMessagesQuery(q: "hi"))

        XCTAssertEqual(first.nextOffset, 40)
        XCTAssertNil(last.nextOffset)
        XCTAssertEqual(
            requests.values.map { $0.url?.path },
            ["/chats/10/messages/search", "/chats/10/messages/search"])
        let urls = try requests.values.map { try XCTUnwrap($0.url) }
        XCTAssertEqual(
            URLComponents(url: urls[0], resolvingAgainstBaseURL: false)?.queryItems,
            [
                URLQueryItem(name: "q", value: "早上 好&x"),
                URLQueryItem(name: "sort", value: "newest"),
                URLQueryItem(name: "limit", value: "20"),
                URLQueryItem(name: "offset", value: "20"),
            ])
        XCTAssertEqual(
            URLComponents(url: urls[1], resolvingAgainstBaseURL: false)?.queryItems,
            [
                URLQueryItem(name: "q", value: "hi"),
                URLQueryItem(name: "sort", value: "relevance"),
            ])
    }

    func testFilteredMessageSearchEncodesFiltersAndDecodesOffsetPaging() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return requests.values.count == 1
                ? (200, #"{"messages":[],"nextOffset":40}"#)
                : (200, #"{"messages":[],"nextOffset":null}"#)
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession()
        )

        let page = try await client.searchFilteredMessages(
            query: .init(
                q: "早上 好&x+y", chatID: "9223372036854775807", threadID: "0", senderUID: 7,
                after: Date(timeIntervalSince1970: 0.125),
                before: Date(timeIntervalSince1970: 86400.875),
                hasAttachment: true, hasLink: true, sort: .newest, limit: 20, offset: 20
            ))
        let filterOnly = try await client.searchFilteredMessages(query: .init(hasLink: true))

        XCTAssertEqual(page.nextOffset, 40)
        XCTAssertNil(filterOnly.nextOffset)
        XCTAssertEqual(requests.values.map(\.httpMethod), ["GET", "GET"])
        XCTAssertEqual(
            requests.values.map { $0.url?.path }, ["/messages/search", "/messages/search"])
        XCTAssertEqual(
            requests.values.map { $0.value(forHTTPHeaderField: "Authorization") },
            ["Bearer candidate", "Bearer candidate"])

        let urls = try requests.values.map { try XCTUnwrap($0.url) }
        let items = try XCTUnwrap(
            URLComponents(url: urls[0], resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(
            Set(items),
            [
                URLQueryItem(name: "q", value: "早上 好&x+y"),
                URLQueryItem(name: "chatId", value: "9223372036854775807"),
                URLQueryItem(name: "threadId", value: "0"),
                URLQueryItem(name: "senderUid", value: "7"),
                URLQueryItem(name: "after", value: "1970-01-01T00:00:00.125Z"),
                URLQueryItem(name: "before", value: "1970-01-02T00:00:00.875Z"),
                URLQueryItem(name: "hasAttachment", value: "true"),
                URLQueryItem(name: "hasLink", value: "true"),
                URLQueryItem(name: "sort", value: "newest"),
                URLQueryItem(name: "limit", value: "20"),
                URLQueryItem(name: "offset", value: "20"),
            ])
        XCTAssertEqual(
            URLComponents(url: urls[1], resolvingAgainstBaseURL: false)?.queryItems,
            [URLQueryItem(name: "hasLink", value: "true")])
    }

    func testThreadSubscriptionUsesSubscribeRouteForStatusAndMutations() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return request.httpMethod == "GET"
                ? (200, #"{"subscribed":true,"archived":true}"#) : (204, "")
        }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            session: testSession()
        )

        let status = try await client.threadSubscriptionStatus(chatID: "10", threadID: "80")
        try await client.subscribeThread(chatID: "10", threadID: "80")

        XCTAssertEqual(status, ThreadSubscriptionStatus(subscribed: true, archived: true))
        XCTAssertEqual(requests.values.map(\.httpMethod), ["GET", "PUT"])
        XCTAssertEqual(
            Set(requests.values.map { $0.url?.path }), ["/chats/10/threads/80/subscribe"])
    }

    func testSendThreadMessageUsesThreadRouteAndPreservesMessageBody() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            let body =
                try? JSONSerialization.jsonObject(with: requestBody(request)) as? [String: Any]
            XCTAssertEqual(body?["messageType"] as? String, "text")
            XCTAssertEqual(body?["message"] as? String, "Thread reply")
            XCTAssertEqual(body?["clientGeneratedId"] as? String, "reply-attempt")
            XCTAssertEqual(body?["replyToId"] as? String, "41")
            XCTAssertNil(body?["attachmentIds"])
            return (
                200,
                #"""
                {
                  "id": "42",
                  "chatId": "chat/one",
                  "clientGeneratedId": "reply-attempt",
                  "messageType": "text",
                  "sender": {"uid": 1, "gender": 0, "name": "Ada"},
                  "createdAt": "2026-09-01T01:02:03Z",
                  "isEdited": false,
                  "isDeleted": false,
                  "hasAttachments": false,
                  "attachments": [],
                  "reactions": [],
                  "message": "Thread reply",
                  "replyRootId": "root#two"
                }
                """#
            )
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            token: "candidate",
            session: testSession()
        )

        let response = try await client.sendThreadMessage(
            chatID: "chat/one",
            threadID: "root#two",
            body: CreateMessageBody(
                messageType: .text,
                clientGeneratedId: "reply-attempt",
                message: "Thread reply",
                replyToId: MessageID(41)
            )
        )

        XCTAssertEqual(response.id, MessageID(42))
        XCTAssertEqual(response.replyRootId, "root#two")
        XCTAssertEqual(response.message, "Thread reply")
        let request = try XCTUnwrap(requests.values.first)
        let components = try XCTUnwrap(
            URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(
            components.percentEncodedPath, "/chats/chat%2Fone/threads/root%23two/messages")
        XCTAssertNil(components.query)
        XCTAssertNil(components.fragment)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
    }

    func testOutboxConflictDecodesOnlyStructured409FromSendAndForward() async throws {
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let detail = #"""
            {"code":"clientGeneratedIdConflict","existingMessage":{
                "id":"42","chatId":"10","clientGeneratedId":"same-id",
                "messageType":"text","message":"Already accepted","replyRootId":"20",
                "sender":{"uid":1,"gender":0,"name":"Ada"},
                "createdAt":"2026-09-01T01:02:03.125Z","isEdited":false,"isDeleted":false,
                "hasAttachments":false,"attachments":[],"reactions":[]
            }}
            """#
        let create = CreateMessageBody(
            messageType: .text, clientGeneratedId: "same-id", message: "different")
        let forward = ForwardMessageBody(sourceChatId: "30", clientGeneratedId: "same-id")
        for isForward in [false, true] {
            StubURLProtocol.handler = { request in
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
                return (409, detail)
            }
            do {
                if isForward {
                    _ = try await client.forwardMessage(
                        chatID: "10", messageID: MessageID(7), body: forward)
                } else {
                    _ = try await client.sendThreadMessage(
                        chatID: "10", threadID: "20", body: create)
                }
                XCTFail("A 409 must not return as a successful create")
            } catch let error as APIError {
                let existing = try XCTUnwrap(error.conflictingExistingMessage)
                XCTAssertEqual(existing.id, MessageID(42))
                XCTAssertEqual(existing.clientGeneratedId, "same-id")
                XCTAssertEqual(existing.replyRootId, "20")
                XCTAssertEqual(existing.sender.uid, 1)
                XCTAssertEqual(existing.message, "Already accepted")
                XCTAssertEqual(
                    existing.createdAt.timeIntervalSince1970.truncatingRemainder(dividingBy: 1),
                    0.125)
            }
        }

        for body in [
            "Duplicate client generated id",
            #"{"code":"clientGeneratedIdConflict","existingMessage":{}}"#,
        ] {
            StubURLProtocol.handler = { _ in (409, body) }
            do {
                _ = try await client.sendMessage(chatID: "10", body: create)
                XCTFail("Expected a conflict")
            } catch let error as APIError {
                XCTAssertNil(error.conflictingExistingMessage)
            }
        }
    }

    func testConversationPagesUseInteractiveTimeoutWithoutShorteningCreate() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            if request.httpMethod == "POST" { return (503, "Unavailable") }
            switch request.url?.path {
            case "/chats": return (200, #"{"chats":[]}"#)
            case "/threads": return (200, #"{"threads":[]}"#)
            default: return (200, #"{"messages":[]}"#)
            }
        }
        let client = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!, requestTimeout: 40),
            token: "candidate", session: testSession())
        _ = try await client.listChats(query: .init())
        _ = try await client.listThreads(query: .init())
        _ = try await client.listMessages(chatID: "10")
        do {
            _ = try await client.sendMessage(
                chatID: "10",
                body: .init(messageType: .text, clientGeneratedId: "stable", message: "text"))
            XCTFail("A create must not retry at the transport layer after HTTP 503")
        } catch APIError.http(status: 503, body: _) {}
        XCTAssertEqual(requests.values.map(\.timeoutInterval), [15, 15, 15, 40])
    }

    func testAttachmentUploadOmitsOrderAndMessageKeepsAttachmentIDOrder() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (
                200,
                #"{"attachmentId":"new","uploadUrl":"https://media.example/upload","uploadHeaders":{}}"#
            )
        }
        let client = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: nil, session: testSession())
        let upload = try await client.requestAttachmentUpload(
            fileName: "image.png", contentType: "image/png", purpose: .media,
            size: 123, width: 320, height: 240)
        XCTAssertEqual(upload.attachmentId, "new")
        let request = try XCTUnwrap(requests.values.first)
        let wire = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(request)) as? [String: Any])
        XCTAssertEqual(request.url?.path, "/attachments/upload-url")
        XCTAssertNil(wire["order"])
        XCTAssertEqual(wire["filename"] as? String, "image.png")
        XCTAssertEqual(wire["contentType"] as? String, "image/png")
        XCTAssertEqual(wire["purpose"] as? String, "media")
        XCTAssertEqual(wire["size"] as? Int, 123)
        XCTAssertEqual(wire["width"] as? Int, 320)
        XCTAssertEqual(wire["height"] as? Int, 240)
        let body = CreateMessageBody(
            messageType: .text, clientGeneratedId: "ordered",
            attachmentIds: ["second", "first"])
        let messageWire = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any])
        XCTAssertEqual(messageWire["attachmentIds"] as? [String], ["second", "first"])
    }

    func testOutboxRequestsCaptureRetryAfterWithoutChangingOtherHTTPErrors() async throws {
        let client = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: nil, session: testSession())
        let create = CreateMessageBody(
            messageType: .text, clientGeneratedId: "one", message: "text")
        let sourceID = MessageID(7)
        let requests: [(Int, () async throws -> Void)] = [
            (408, { _ = try await client.sendMessage(chatID: "10", body: create) }),
            (
                429,
                {
                    _ = try await client.sendThreadMessage(
                        chatID: "10", threadID: "20", body: create)
                }
            ),
            (
                503,
                {
                    _ = try await client.forwardMessage(
                        chatID: "10", messageID: sourceID,
                        body: ForwardMessageBody(sourceChatId: "30", clientGeneratedId: "two"))
                }
            ),
            (
                502,
                {
                    _ = try await client.forwardMessages(
                        chatID: "10",
                        body: ForwardMessagesBody(
                            sourceChatId: "30", messageIds: [sourceID], clientGeneratedId: "three"))
                }
            ),
            (429, { _ = try await client.groupInfo(chatID: "10") }),
            (503, { _ = try await client.friendRelationship(peerUID: 2) }),
            (502, { _ = try await client.getMessage(chatID: "10", messageID: sourceID) }),
            (500, { _ = try await client.attachmentConfig() }),
            (
                429,
                {
                    _ = try await client.requestAttachmentUpload(
                        fileName: "file.txt", contentType: "text/plain", purpose: .file,
                        size: 10, width: 0, height: 0)
                }
            ),
        ]
        let responseBody = "Try again later"
        let dateHeader = "Sun, 06 Nov 1994 08:49:37 GMT"
        let expectedDate = Date(timeIntervalSince1970: 784_111_777)
        StubURLProtocol.responseHeaders = ["retry-after": dateHeader]
        for (status, request) in requests {
            StubURLProtocol.handler = { _ in (status, responseBody) }
            do {
                try await request()
                XCTFail("Expected a retryable HTTP \(status)")
            } catch let error as APIError {
                guard case .retryableHTTP(let actualStatus, let body, _) = error else {
                    XCTFail("Expected retry metadata, got \(error)")
                    continue
                }
                XCTAssertEqual(actualStatus, status)
                XCTAssertEqual(body, Data(responseBody.utf8))
                XCTAssertEqual(error.bodyText, responseBody)
                XCTAssertEqual(error.retryAfter, expectedDate)
            }
        }

        for (status, field, usesOutboxEndpoint) in [
            (429, nil, true), (503, "-2", true), (409, dateHeader, true),
            (401, dateHeader, true), (503, dateHeader, false),
        ] {
            StubURLProtocol.responseHeaders = field.map { ["Retry-After": $0] } ?? [:]
            StubURLProtocol.handler = { _ in (status, responseBody) }
            do {
                if usesOutboxEndpoint {
                    _ = try await client.sendMessage(chatID: "10", body: create)
                } else {
                    _ = try await client.me()
                }
                XCTFail("Expected a plain HTTP \(status)")
            } catch APIError.http(let actualStatus, let body) {
                XCTAssertEqual(actualStatus, status)
                XCTAssertEqual(body, Data(responseBody.utf8))
            }
        }
    }

    func testRetryAfterParsesDeltaSecondsAndHTTPDates() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let expectedDate = Date(timeIntervalSince1970: 784_111_777)
        XCTAssertEqual(APIError.retryDate(from: " 15\t", now: now), now.addingTimeInterval(15))
        XCTAssertEqual(APIError.retryDate(from: "0", now: now), now)
        XCTAssertEqual(
            APIError.retryDate(from: "Sunday, 06-Nov-94 08:49:37 GMT", now: now), expectedDate)
        XCTAssertEqual(APIError.retryDate(from: "Sun Nov  6 08:49:37 1994", now: now), expectedDate)
        for invalid in [nil, "", "-5", "+5", "1.5", "tomorrow", "99999999999999999999"] {
            XCTAssertNil(APIError.retryDate(from: invalid, now: now))
        }
    }

    func testUnarchiveUsesDeleteArchiveRoutesAndAcceptsEmpty204() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (204, "")
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            token: "candidate",
            session: testSession()
        )

        try await client.unarchiveChat(chatID: "chat/one")
        try await client.unarchiveThread(chatID: "chat/one", threadID: "root#two")

        let components = try requests.values.map {
            try XCTUnwrap(URLComponents(url: try XCTUnwrap($0.url), resolvingAgainstBaseURL: false))
        }
        XCTAssertEqual(
            components.map(\.percentEncodedPath),
            [
                "/chats/chat%2Fone/archive",
                "/chats/chat%2Fone/threads/root%23two/archive",
            ])
        for request in requests.values {
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.url?.query)
            XCTAssertNil(request.url?.fragment)
        }
    }

    func testUnarchivePreservesServerErrors() async throws {
        let body = #"{"error":"Membership required"}"#
        StubURLProtocol.handler = { _ in (403, body) }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: ChahuaConfiguration(baseURL: URL(string: "https://api.example")!),
            token: "candidate",
            session: testSession()
        )

        do {
            try await client.unarchiveChat(chatID: "10")
            XCTFail("Expected the chat restore to fail")
        } catch APIError.http(let status, let responseBody) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(responseBody, Data(body.utf8))
        }
        do {
            try await client.unarchiveThread(chatID: "10", threadID: "80")
            XCTFail("Expected the thread restore to fail")
        } catch APIError.http(let status, let responseBody) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(responseBody, Data(body.utf8))
        }
    }

    func testCombinedInviteRulesUseTaggedWireFormatAndOmitLegacyMembershipField() throws {
        let id = "9007199254740993"
        let rules: [InviteRequirement] = [
            .chatMembership(chatId: id), .minimumReadAccess(minimum: 10),
            .medals(medalIds: [5, 9]),
        ]
        for (kind, requirement) in [
            ("anyOf", InviteRequirement.anyOf(rules: rules)), ("allOf", .allOf(rules: rules)),
        ] {
            let data = try JSONCoding.encoder.encode(
                CreateGroupInviteBody(
                    chatId: "40", inviteType: .generic, requirement: requirement,
                    requiresApproval: true, approvalQuestion: "Why?"))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(body["requiredChatId"])
            XCTAssertNil(body["targetUid"])
            XCTAssertEqual(body["requiresApproval"] as? Bool, true)
            XCTAssertEqual(body["approvalQuestion"] as? String, "Why?")
            let condition = try XCTUnwrap(body["requirement"] as? [String: Any])
            XCTAssertEqual(condition["type"] as? String, kind)
            let items = try XCTUnwrap(condition["rules"] as? [[String: Any]])
            XCTAssertEqual(
                items.compactMap { $0["type"] as? String },
                ["chatMembership", "minimumReadAccess", "medals"])
            XCTAssertEqual(items.first?["chatId"] as? String, id)
            XCTAssertEqual(items.last?["medalIds"] as? [Int], [5, 9])
            let decoded = try JSONCoding.decoder.decode(
                InviteRequirement.self, from: JSONSerialization.data(withJSONObject: condition))
            XCTAssertEqual(decoded, requirement)
        }
    }

    func testJoinRequestsPreserveOpaqueCursorAndSeparateApplicationFromDecision() async throws {
        let id = "9007199254740993"
        let cursor = "2026-09-01T01:02:03+00:00|42"
        let pending =
            #"{"id":"9007199254740993","inviteId":"22","chatId":"42","applicantUid":17,"status":"pending","verificationQuestion":"Why?","verificationMessage":"Welcome","createdAt":"2026-09-01T01:02:03Z"}"#
        StubURLProtocol.handler = { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/invites/join-requests"):
                let body = try JSONDecoder().decode(
                    [String: String].self, from: requestBody(request))
                XCTAssertEqual(body, ["code": "code", "verificationMessage": "Welcome"])
                return (200, pending)
            case ("GET", "/invites/join-requests"):
                let query =
                    URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                    ?? []
                XCTAssertEqual(query.first { $0.name == "after" }?.value, cursor)
                XCTAssertEqual(query.first { $0.name == "chatId" }?.value, "42")
                return (200, #"{"requests":[\#(pending)]}"#)
            case ("POST", "/invites/join-requests/9007199254740993/decision"):
                let body = try JSONDecoder().decode(
                    [String: String].self, from: requestBody(request))
                XCTAssertEqual(body, ["decision": "reject"])
                return (200, pending.replacingOccurrences(of: "pending", with: "rejected"))
            default: throw APIError.unexpectedResponse
            }
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let applied = try await client.applyForGroupInvite(
            code: "code", verificationMessage: "Welcome")
        XCTAssertEqual(applied.id, id)
        let page = try await client.listInviteJoinRequests(chatID: "42", after: cursor)
        XCTAssertEqual(page.requests.first?.verificationQuestion, "Why?")
        XCTAssertEqual(page.requests.first?.verificationMessage, "Welcome")
        let reviewed = try await client.decideInviteJoinRequest(id: applied.id, decision: .reject)
        XCTAssertEqual(reviewed.status, .rejected)
    }

    func testInvitePreviewDecodesEligibilityAndActualGroupCreationDate() async throws {
        let requests = RequestRecorder()
        let body = #"""
            {"alreadyMember":false,"canJoin":false,"canApply":false,
             "chat":{"id":"group","name":"Members","createdAt":"2020-01-02T03:04:05Z",
                     "speakingMode":"threadsOnly"},
             "invite":{"id":"invite","chatId":"group","code":"code","createdAt":"2026-09-01T01:02:03Z",
                       "inviteType":"targeted","targetUid":17,"requiresApproval":false}}
            """#
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (200, body)
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let denied = try await client.previewGroupInvite(code: "code")
        XCTAssertFalse(denied.canJoin)
        XCTAssertFalse(denied.alreadyMember)
        XCTAssertEqual(denied.chat.speakingMode, .threadsOnly)
        XCTAssertEqual(
            denied.chat.createdAt, ISO8601DateFormatter().date(from: "2020-01-02T03:04:05Z"))
        XCTAssertNotEqual(denied.chat.createdAt, denied.invite.createdAt)
        let allowed = try JSONCoding.decoder.decode(
            GroupInvitePreview.self,
            from: Data(
                body.replacingOccurrences(of: #""canJoin":false"#, with: #""canJoin":true"#).utf8))
        XCTAssertTrue(allowed.canJoin)
        let request = try XCTUnwrap(requests.values.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/invites/invite")
        XCTAssertEqual(
            URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?
                .queryItems,
            [URLQueryItem(name: "inviteCode", value: "code")])
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")

        // Active-list continuation must preserve the opaque timestamp/ID cursor
        // through URL query encoding.
        let cursor = "2026-09-01T01:02:03+00:00|42"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let firstPage = String(
            decoding: try encoder.encode(
                GroupInvitesPage(invites: [denied.invite], nextCursor: cursor)),
            as: UTF8.self)
        StubURLProtocol.handler = { request in
            requests.append(request)
            let query =
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first { $0.name == "activeOnly" }?.value, "true")
            if let after = query.first(where: { $0.name == "after" }) {
                XCTAssertEqual(after.value, cursor)
                return (200, #"{"invites":[]}"#)
            }
            return (200, firstPage)
        }
        let first = try await client.listGroupInvites(chatID: "group", activeOnly: true, after: nil)
        XCTAssertEqual(first.invites.first?.id, denied.invite.id)
        let last = try await client.listGroupInvites(
            chatID: "group", activeOnly: true, after: try XCTUnwrap(first.nextCursor))
        XCTAssertTrue(last.invites.isEmpty)
        XCTAssertNil(last.nextCursor)
    }

    func testInvitePreviewRejectsMissingAndNonBooleanEligibility() async throws {
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        for eligibility in [
            "", #""canJoin":null,"#, #""canJoin":"true","#, #""canJoin":1,"#,
            #""canJoin":[],"#, #""canJoin":{},"#,
        ] {
            let body = #"""
                {"alreadyMember":false,\#(eligibility)"chat":{"id":"group"},
                 "invite":{"id":"invite","chatId":"group","code":"code",
                           "createdAt":"2026-09-01T01:02:03Z","inviteType":"generic","requiresApproval":false},
                 "canApply":false}
                """#
            StubURLProtocol.handler = { _ in (200, body) }
            do {
                _ = try await client.previewGroupInvite(code: "code")
                XCTFail("Missing or invalid canJoin must fail closed: \(eligibility)")
            } catch APIError.decoding(let status, _) {
                XCTAssertEqual(status, 200)
            }
        }
    }

    func testGroupCreationDateRemainsOptionalForSparseSnapshotsAndRoundTrips() throws {
        for body in [#"{"id":"group"}"#, #"{"id":"group","createdAt":null}"#] {
            let group = try JSONCoding.decoder.decode(GroupInfoResponse.self, from: Data(body.utf8))
            XCTAssertNil(group.createdAt)
            XCTAssertEqual(group.kind, .group)
        }
        XCTAssertNil(GroupInfoResponse(id: "group", kind: .group).createdAt)
        let date = Date(timeIntervalSince1970: 1_577_934_245)
        let group = GroupInfoResponse(id: "group", createdAt: date, kind: .group)
        XCTAssertEqual(
            try JSONCoding.decoder.decode(
                GroupInfoResponse.self, from: JSONCoding.encoder.encode(group)), group)
        XCTAssertThrowsError(
            try JSONCoding.decoder.decode(
                GroupInfoResponse.self,
                from: Data(#"{"id":"group","createdAt":"not-a-date"}"#.utf8)))
    }

    func testGroupMetadataAndMemberMutationsUseDocumentedWireContract() async throws {
        let requests = RequestRecorder()
        let member = #"""
            {"uid":17,"username":"Ada","avatarUrl":null,"role":"admin","speakingMode":"unrestricted",
             "joinedAt":"2026-09-01T01:02:03Z","gender":0,"userGroup":null}
            """#
        StubURLProtocol.handler = { request in
            requests.append(request)
            let path = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .percentEncodedPath
            switch (request.httpMethod, path) {
            case ("GET", "/group/chat%2Fone"):
                return (
                    200,
                    #"""
                    {"id":"chat/one","name":"Engineering","description":"Release work",
                     "avatar":null,"mutedUntil":"2026-09-01T02:02:03.250Z",
                     "myRole":"admin","kind":"group","peer":null,"speakingMode":"threadsOnly",
                     "mySpeakingMode":"unrestricted","effectiveSpeakingMode":"unrestricted",
                     "membershipMessagePolicy":{"visibility":"admins","canView":true}}
                    """#
                )
            case ("GET", "/group/chat%2Fone/members"):
                return (200, #"{"members":[\#(member)],"nextCursor":17,"canManageMembers":true}"#)
            case ("PATCH", "/group/chat%2Fone/members/17"):
                return (200, member)
            case ("DELETE", "/group/chat%2Fone/members/17"):
                return (204, "")
            case ("PUT", "/group/chat%2Fone/notification-setting"):
                return (
                    200,
                    #"{"chatId":"chat/one","kind":"group","archived":true,"isMuted":true,"mutedUntil":"2026-09-01T03:02:03Z"}"#
                )
            case ("PUT", "/group/chat%2Fone/speaking-mode"):
                return (200, #"{"chatId":"chat/one","speakingMode":"readOnly"}"#)
            case ("PUT", "/group/chat%2Fone/members/17/speaking-mode"):
                return (
                    200,
                    #"{"chatId":"chat/one","uid":17,"role":"member","speakingMode":"repliesOnly","groupSpeakingMode":"threadsOnly","effectiveSpeakingMode":"repliesOnly"}"#
                )
            case ("PUT", "/users/me/chat-settings"):
                return (200, #"{"showMembershipMessages":false,"showUnreadMessageCount":true}"#)
            default:
                return (404, "")
            }
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())

        let group = try await client.groupInfo(chatID: "chat/one")
        let page = try await client.listMembers(
            chatID: "chat/one", query: .init(q: "ada", mode: "submitted", limit: 20, after: 9))
        let updated = try await client.updateGroupMemberRole(
            chatID: "chat/one", uid: 17, role: .admin)
        try await client.removeGroupMember(chatID: "chat/one", uid: 17, deleteMessages: nil)
        let timedMute = try await client.updateChatNotificationSetting(
            chatID: "chat/one", request: .init(mode: .temporarilyMuted, durationSeconds: 3_600))
        let indefiniteMute = try await client.updateChatNotificationSetting(
            chatID: "chat/one", request: .init(mode: .alwaysMuted))
        let groupMode = try await client.updateGroupSpeakingMode(
            chatID: "chat/one", speakingMode: .readOnly)
        let memberMode = try await client.updateMemberSpeakingMode(
            chatID: "chat/one", uid: 17, speakingMode: .repliesOnly)
        let chatSettings = try await client.updateChatSettings(.init(showMembershipMessages: false))
        XCTAssertEqual(groupMode, .init(chatId: "chat/one", speakingMode: .readOnly))
        XCTAssertEqual(memberMode.effectiveSpeakingMode, .repliesOnly)
        XCTAssertFalse(chatSettings.showMembershipMessages)
        XCTAssertTrue(chatSettings.showUnreadMessageCount)

        XCTAssertEqual(group.description, "Release work")
        XCTAssertEqual(group.myRole, .admin)
        XCTAssertEqual(group.speakingMode, .threadsOnly)
        XCTAssertEqual(group.mySpeakingMode, .unrestricted)
        XCTAssertEqual(group.effectiveSpeakingMode, .unrestricted)
        XCTAssertEqual(group.membershipMessagePolicy, .init(visibility: .admins, canView: true))
        XCTAssertEqual(
            try XCTUnwrap(group.mutedUntil).timeIntervalSince1970, 1_788_228_123.25,
            accuracy: 0.0001)
        XCTAssertEqual(
            page.members,
            [.init(uid: 17, username: "Ada", role: .admin, speakingMode: .unrestricted)])
        XCTAssertEqual(page.nextCursor, 17)
        XCTAssertTrue(page.canManageMembers)
        XCTAssertEqual(updated.role, .admin)
        XCTAssertEqual(timedMute, indefiniteMute)

        let recorded = requests.values
        XCTAssertEqual(
            recorded.map(\.httpMethod),
            ["GET", "GET", "PATCH", "DELETE", "PUT", "PUT", "PUT", "PUT", "PUT"])
        let components = try recorded.map {
            try XCTUnwrap(URLComponents(url: try XCTUnwrap($0.url), resolvingAgainstBaseURL: false))
        }
        XCTAssertEqual(
            components.map(\.percentEncodedPath),
            [
                "/group/chat%2Fone", "/group/chat%2Fone/members", "/group/chat%2Fone/members/17",
                "/group/chat%2Fone/members/17", "/group/chat%2Fone/notification-setting",
                "/group/chat%2Fone/notification-setting",
                "/group/chat%2Fone/speaking-mode",
                "/group/chat%2Fone/members/17/speaking-mode", "/users/me/chat-settings",
            ])
        XCTAssertEqual(
            components[1].queryItems,
            [
                URLQueryItem(name: "q", value: "ada"),
                URLQueryItem(name: "mode", value: "submitted"),
                URLQueryItem(name: "limit", value: "20"),
                URLQueryItem(name: "after", value: "9"),
            ])
        XCTAssertTrue(
            recorded.allSatisfy {
                $0.value(forHTTPHeaderField: "Authorization") == "Bearer candidate"
            })

        XCTAssertNil(components[3].query)
        for (scope, expected) in [(MemberMessageRecall.last24Hours, "last24h"), (.all, "all")] {
            try await client.removeGroupMember(chatID: "chat/one", uid: 17, deleteMessages: scope)
            let request = try XCTUnwrap(requests.values.last)
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.query, "deleteMessages=\(expected)")
        }

        let updateBody = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: requestBody(recorded[2])) as? [String: String])
        XCTAssertEqual(updateBody, ["role": "admin"])
        let timedMuteBody = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: requestBody(recorded[4])) as? [String: Any])
        XCTAssertEqual(timedMuteBody["durationSeconds"] as? Int, 3_600)
        XCTAssertEqual(timedMuteBody["mode"] as? String, "temporarilyMuted")
        let indefiniteMuteBody = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: requestBody(recorded[5])) as? [String: Any])
        XCTAssertNil(indefiniteMuteBody["durationSeconds"])
        XCTAssertEqual(indefiniteMuteBody["mode"] as? String, "alwaysMuted")
        let settingsBody = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: requestBody(recorded[8])) as? [String: Bool])
        XCTAssertEqual(settingsBody, ["showMembershipMessages": false])
    }

    func testChatSettingsUnreadPatchAndMePropagation() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (200, #"{"showMembershipMessages":false,"showUnreadMessageCount":true}"#)
        }
        let client = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())
        let settings = try await client.updateChatSettings(.init(showUnreadMessageCount: true))
        let request = try XCTUnwrap(requests.values.first)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/users/me/chat-settings")
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: requestBody(request)) as? [String: Bool])
        XCTAssertEqual(body, ["showUnreadMessageCount": true])
        let me = try JSONCoding.decoder.decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[],"showMembershipMessages":true,"showUnreadMessageCount":false}"#
                    .utf8))
        XCTAssertEqual(me.showUnreadMessageCount, false)
        let updated = me.withChatSettings(settings)
        XCTAssertEqual(updated.showMembershipMessages, false)
        XCTAssertEqual(updated.showUnreadMessageCount, true)
        XCTAssertEqual(updated.uid, me.uid)
    }

    func testReactionPathsPreserveEmojiAndReservedCharactersAsSingleSegments() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (204, "")
        }
        let client = ChahuaClient(
            configuration: ChahuaConfiguration(
                baseURL: URL(string: "https://api.example/base%20path/")!),
            token: "candidate",
            session: testSession()
        )
        let emojis = ["👩🏽‍💻", "#️⃣", "/", "%2F"]
        for emoji in emojis {
            try await client.putReaction(chatID: "chat/one", messageID: MessageID(2), emoji: emoji)
            try await client.deleteReaction(
                chatID: "chat/one", messageID: MessageID(2), emoji: emoji)
        }

        XCTAssertEqual(requests.values.count, emojis.count * 2)
        for (index, request) in requests.values.enumerated() {
            let components = try XCTUnwrap(
                URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            let segments = components.percentEncodedPath.split(separator: "/").map(String.init)
            XCTAssertEqual(segments.count, 7)
            XCTAssertEqual(
                Array(segments.prefix(6)),
                ["base%20path", "chats", "chat%2Fone", "messages", "2", "reactions"])
            XCTAssertEqual(segments.last?.removingPercentEncoding, emojis[index / 2])
            XCTAssertNil(components.query)
            XCTAssertNil(components.fragment)
            XCTAssertEqual(request.httpMethod, index.isMultiple(of: 2) ? "PUT" : "DELETE")
            XCTAssertNil(request.httpBody)
        }
    }

    func testStickerLibraryAndFlatDetailsDecodeServerResponses() async throws {
        let sticker = #"""
            {"id":"sticker-one","emoji":":wave:","createdAt":"2026-09-01T01:02:03.456Z","isFavorited":true,
             "media":{"id":"media-one","url":"https://cdn.example/sticker.webm","contentType":"video/webm","size":4096,"width":320,"height":null}}
            """#
        let pack = #"""
            {"id":"pack-one","ownerUid":42,"ownerName":null,"name":"Greetings","description":"Hello","visibility":"public",
             "createdAt":"2026-09-01T01:02:03Z","updatedAt":"2026-09-01T01:02:04.250Z",
             "stickerCount":1,"isSubscribed":true,
             "previewSticker":{"id":"sticker-one","emoji":":wave:",
               "media":{"id":"media-one","url":"https://cdn.example/sticker.webm","contentType":"video/webm","size":4096}}}
            """#
        let flatPack = String(pack.dropLast()) + ",\"stickers\":[\(sticker)]}"
        let flatSticker = String(sticker.dropLast()) + ",\"pack\":\(pack)}"
        let discoveryPack =
            String(pack.dropLast())
            + #","previewStickers":[],"recentSubscriberCount":6,"subscriberCount":20}"#
        StubURLProtocol.handler = { request in
            guard request.httpMethod == "GET",
                request.value(forHTTPHeaderField: "Authorization") == "Bearer candidate"
            else { return (403, "") }
            switch request.url?.path {
            case "/stickers/packs":
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                    .queryItems
                guard
                    query == [
                        URLQueryItem(name: "q", value: "wave & hello"),
                        URLQueryItem(name: "sort", value: "subscribers"),
                        URLQueryItem(name: "limit", value: "20"),
                        URLQueryItem(name: "offset", value: "20"),
                    ]
                else { return (400, "Invalid discovery query") }
                return (
                    200,
                    """
                    {"packs":[\(discoveryPack)],"hasMore":true,"recentWindowDays":30,
                     "statsUpdatedAt":"2026-09-01T01:02:04Z"}
                    """
                )
            case "/stickers/packs/mine/owned", "/stickers/packs/mine/subscribed":
                return (200, "{\"packs\":[\(pack)]}")
            case "/stickers/mine/favorites":
                return (200, "{\"stickers\":[\(sticker)]}")
            case "/stickers/packs/pack-one":
                return (200, flatPack)
            case "/stickers/sticker-one":
                return (200, flatSticker)
            default:
                return (404, "")
            }
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())

        let owned = try await client.listOwnedStickerPacks()
        let subscribed = try await client.listSubscribedStickerPacks()
        let favorites = try await client.listFavoriteStickers()
        let packDetail = try await client.getStickerPack(id: "pack-one")
        let stickerDetail = try await client.getSticker(id: "sticker-one")
        let discovery = try await client.discoverStickerPacks(
            query: "wave & hello", sort: .subscribers, limit: 20, offset: 20)

        XCTAssertEqual(owned.map(\.id), ["pack-one"])
        XCTAssertEqual(subscribed, owned)
        XCTAssertEqual(packDetail.pack, owned.first)
        XCTAssertEqual(packDetail.stickers, favorites)
        XCTAssertEqual(stickerDetail.sticker, favorites.first)
        XCTAssertEqual(stickerDetail.pack, owned.first)
        XCTAssertEqual(packDetail.pack.ownerUid, 42)
        XCTAssertNil(packDetail.pack.ownerName)
        XCTAssertEqual(
            packDetail.pack.updatedAt.timeIntervalSince(packDetail.pack.createdAt), 1.25,
            accuracy: 0.0001)
        XCTAssertEqual(packDetail.pack.previewSticker?.media.contentType, "video/webm")
        XCTAssertNil(packDetail.pack.previewSticker?.media.width)
        XCTAssertEqual(stickerDetail.sticker.isFavorited, true)
        XCTAssertNil(stickerDetail.sticker.name)
        XCTAssertEqual(stickerDetail.sticker.media.width, 320)
        XCTAssertNil(stickerDetail.sticker.media.height)
        let discovered = try XCTUnwrap(discovery.packs.first)
        XCTAssertEqual(discovered.pack, owned.first)
        XCTAssertEqual(discovered.pack.visibility, .public)
        XCTAssertEqual(discovered.recentSubscriberCount, 6)
        XCTAssertEqual(discovered.subscriberCount, 20)
        XCTAssertTrue(discovery.hasMore)
        XCTAssertEqual(discovery.recentWindowDays, 30)
    }

    func testStickerMutationsUseBodylessPutAndDeleteAndPreserveErrors() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            if request.url?.path == "/stickers/forbidden/favorite" { return (403, "Forbidden") }
            return (204, "")
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())

        try await client.setStickerFavorite(id: "sticker/one", favorite: true)
        try await client.setStickerFavorite(id: "sticker/one", favorite: false)
        try await client.setStickerPackSubscription(id: "pack#one", subscribed: true)
        try await client.setStickerPackSubscription(id: "pack#one", subscribed: false)

        let components = try requests.values.map {
            try XCTUnwrap(URLComponents(url: try XCTUnwrap($0.url), resolvingAgainstBaseURL: false))
        }
        XCTAssertEqual(
            components.map(\.percentEncodedPath),
            [
                "/stickers/sticker%2Fone/favorite", "/stickers/sticker%2Fone/favorite",
                "/stickers/packs/pack%23one/subscription",
                "/stickers/packs/pack%23one/subscription",
            ])
        XCTAssertEqual(requests.values.map(\.httpMethod), ["PUT", "DELETE", "PUT", "DELETE"])
        for request in requests.values {
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.url?.query)
            XCTAssertNil(request.url?.fragment)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
        }
        do {
            try await client.setStickerFavorite(id: "forbidden", favorite: true)
            XCTFail("A failed favorite mutation must not report success")
        } catch APIError.http(let status, let body) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(body, Data("Forbidden".utf8))
        }
    }

    func testStickerPackManagementUsesServerRequestShapes() async throws {
        let requests = RequestRecorder()
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try Data("sticker payload".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let pack = #"""
            {"id":"pack-one","ownerUid":42,"ownerName":null,"name":"Greetings","description":"Hello","visibility":"public",
             "createdAt":"2026-09-01T01:02:03Z","updatedAt":"2026-09-01T01:02:04Z",
             "stickerCount":0,"isSubscribed":true,"previewSticker":null}
            """#
        let sticker = #"""
            {"id":"sticker-one","emoji":"👋","createdAt":"2026-09-01T01:02:03Z","isFavorited":false,
             "media":{"id":"media-one","url":"https://cdn.example/sticker.png","contentType":"image/png","size":15}}
            """#
        StubURLProtocol.handler = { request in
            requests.append(request)
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/stickers/packs"):
                return (201, pack)
            case ("PATCH", "/stickers/packs/pack-one"):
                return (200, pack)
            case ("PATCH", "/stickers/sticker-one"):
                return (200, sticker)
            case ("DELETE", "/stickers/packs/pack-one"),
                ("DELETE", "/stickers/packs/pack-one/stickers/sticker-one"):
                return (204, "")
            case ("POST", "/stickers/packs/pack-one/stickers"):
                return (201, sticker)
            case ("PUT", "/users/me/stickerpack-order"):
                return (200, "")
            default:
                return (404, "")
            }
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate", session: testSession())

        let created = try await client.createStickerPack(name: "Greetings", description: "Hello")
        XCTAssertEqual(created.id, "pack-one")
        let updated = try await client.updateStickerPack(
            id: "pack-one", name: nil, description: "Updated", visibility: .private)
        XCTAssertEqual(updated.id, "pack-one")
        let uploaded = try await client.uploadStickerToPack(
            id: "pack-one",
            upload: .init(fileURL: fileURL, fileName: "wave\".png", contentType: "image/png"),
            emoji: nil, name: "  Wave  "
        )
        XCTAssertEqual(uploaded.id, "sticker-one")
        _ = try await client.updateSticker(id: uploaded.id, emoji: nil, name: nil)
        try await client.removeStickerFromPack(id: "pack-one", stickerID: "sticker-one")
        try await client.updateStickerPackOrder([
            .init(stickerPackId: "pack-one", lastUsedOn: 1_725_194_096, isAutoSort: true)
        ])
        try await client.deleteStickerPack(id: "pack-one")

        XCTAssertEqual(
            requests.values.map(\.httpMethod),
            ["POST", "PATCH", "POST", "PATCH", "DELETE", "PUT", "DELETE"])
        XCTAssertEqual(
            requests.values.compactMap(\.url).map(\.path),
            [
                "/stickers/packs", "/stickers/packs/pack-one",
                "/stickers/packs/pack-one/stickers", "/stickers/sticker-one",
                "/stickers/packs/pack-one/stickers/sticker-one",
                "/users/me/stickerpack-order", "/stickers/packs/pack-one",
            ])

        let createBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(requests.values[0])) as? [String: Any])
        XCTAssertEqual(createBody["name"] as? String, "Greetings")
        XCTAssertEqual(createBody["description"] as? String, "Hello")
        let updateBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(requests.values[1])) as? [String: Any])
        XCTAssertNil(updateBody["name"])
        XCTAssertEqual(updateBody["description"] as? String, "Updated")
        XCTAssertEqual(updateBody["visibility"] as? String, "private")
        let editBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(requests.values[3])) as? [String: Any])
        XCTAssertTrue(editBody["emoji"] is NSNull)
        XCTAssertTrue(editBody["name"] is NSNull)

        let uploadRequest = requests.values[2]
        let contentType = try XCTUnwrap(uploadRequest.value(forHTTPHeaderField: "Content-Type"))
        let boundary = try XCTUnwrap(contentType.split(separator: "=").last).description
        let multipart = String(decoding: requestBody(uploadRequest), as: UTF8.self)
        XCTAssertTrue(multipart.hasPrefix("--\(boundary)\r\n"))
        XCTAssertFalse(multipart.contains("name=\"emoji\""))
        XCTAssertTrue(multipart.contains("name=\"name\"\r\n\r\nWave\r\n"))
        XCTAssertFalse(multipart.contains("name=\"description\""))
        XCTAssertTrue(multipart.contains("name=\"file\"; filename=\"wave\\\".png\""))
        XCTAssertTrue(multipart.contains("Content-Type: image/png\r\n\r\nsticker payload\r\n"))
        XCTAssertTrue(multipart.hasSuffix("--\(boundary)--\r\n"))

        let orderBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(requests.values[5])) as? [String: Any])
        let order = try XCTUnwrap(orderBody["order"] as? [[String: Any]]).first
        XCTAssertEqual(order?["stickerPackId"] as? String, "pack-one")
        XCTAssertEqual(order?["lastUsedOn"] as? Int, 1_725_194_096)
        XCTAssertEqual(order?["isAutoSort"] as? Bool, true)

        _ = try await client.uploadStickerToPack(
            id: "pack-one",
            upload: .init(fileURL: fileURL, fileName: "wave.png", contentType: "image/png"),
            emoji: "👋", name: "  ")
        let emojiOnly = String(
            decoding: requestBody(try XCTUnwrap(requests.values.last)), as: UTF8.self)
        XCTAssertTrue(emojiOnly.contains("name=\"emoji\"\r\n\r\n👋\r\n"))
        XCTAssertFalse(emojiOnly.contains("name=\"name\""))
    }

    func testReactionDetailsEscapesOpaqueChatIDAndDecodesFullReactorGroups() async throws {
        let requests = RequestRecorder()
        StubURLProtocol.handler = { request in
            requests.append(request)
            return (
                200,
                #"""
                {
                  "reactions": [
                    {
                      "emoji": "👍",
                      "reactors": [
                        {
                          "uid": 42,
                          "name": "Ada",
                          "avatarUrl": "https://cdn.example/ada.png",
                          "sortIndex": 3
                        },
                        {"uid": 7, "name": null, "avatarUrl": null, "sortIndex": null}
                      ]
                    },
                    {"emoji": "🚀", "reactors": []}
                  ]
                }
                """#
            )
        }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: URL(string: "https://api.example")!),
            token: "candidate",
            session: testSession())

        let response = try await client.getReactionDetails(
            chatID: "chat/opaque #1", messageID: MessageID(2))

        XCTAssertEqual(response.reactions.map(\.emoji), ["👍", "🚀"])
        XCTAssertEqual(response.reactions[0].reactors[0].uid, 42)
        XCTAssertEqual(response.reactions[0].reactors[0].name, "Ada")
        XCTAssertEqual(response.reactions[0].reactors[0].avatarUrl, "https://cdn.example/ada.png")
        XCTAssertEqual(response.reactions[0].reactors[0].sortIndex, 3)
        XCTAssertNil(response.reactions[0].reactors[1].name)
        XCTAssertNil(response.reactions[0].reactors[1].avatarUrl)
        XCTAssertNil(response.reactions[0].reactors[1].sortIndex)
        XCTAssertEqual(response.reactions[1].reactors, [])

        let request = try XCTUnwrap(requests.values.first)
        let components = try XCTUnwrap(
            URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(
            components.percentEncodedPath,
            "/chats/chat%2Fopaque%20%231/messages/2/reactions")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate")
    }

    private func testSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private func requestBody(_ request: URLRequest) -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { break }
        data.append(contentsOf: buffer.prefix(count))
    }
    return data
}

private typealias RequestRecorder = Recorder<URLRequest>

private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []
    var values: [Value] { lock.withLock { storage } }
    func append(_ value: Value) { lock.withLock { storage.append(value) } }
}

private final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, String))?
    nonisolated(unsafe) static var responseHeaders: [String: String] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else { fatalError("Missing handler") }
        let result: (Int, String)
        do {
            result = try handler(request)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let headers = ["Content-Type": "application/json"].merging(Self.responseHeaders) {
            _, value in
            value
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: result.0, httpVersion: nil,
            headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
