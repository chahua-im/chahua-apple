import CryptoKit
import Foundation
@preconcurrency import Network
import XCTest

@testable import ChahuaAPI

final class RealtimeConnectionTests: XCTestCase {
    func testSendForwardPreservesOperationAndSourceIDsAndDecodesReplayWithoutMessage() async throws
    {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client: any ChahuaAPIClient = ChahuaClient(
                configuration: .init(baseURL: await server.baseURL, appVersion: "forward-test"),
                token: "installed")
            let params = SendForwardParams(
                clientGeneratedId: "forward-operation-unchanged", chatId: "9007199254740993",
                threadId: "9007199254740997", sourceChatId: "9007199254740995",
                messageIds: [MessageID(9_007_199_254_741_011), MessageID(9_007_199_254_741_009)],
                confirmedPlaceholders: [
                    "9007199254741011": "pendingAudio", "9007199254741009": "nestedForward",
                ])
            await server.setPreviewReply(
                #""result":{"messageId":"9007199254741013","message":{"id":"9007199254741013","chatId":"9007199254740993","clientGeneratedId":"forward-operation-unchanged","messageType":"forwarded","sender":{"uid":1,"gender":0,"name":"Ada"},"createdAt":"2026-09-01T01:02:03Z","isEdited":false,"isDeleted":false,"hasAttachments":false,"attachments":[],"reactions":[],"replyRootId":"9007199254740997"}}"#
            )
            let delivered = try await client.sendForward(params)
            XCTAssertEqual(delivered.messageId, MessageID(9_007_199_254_741_013))
            XCTAssertEqual(delivered.message?.id, delivered.messageId)
            XCTAssertEqual(delivered.message?.messageType, .forwarded)
            XCTAssertEqual(delivered.message?.replyRootId, params.threadId)
            await server.setPreviewReply(#""result":{"messageId":"9007199254741013"}"#)
            let replay = try await client.sendForward(params)
            XCTAssertEqual(replay.messageId, delivered.messageId)
            XCTAssertNil(replay.message, "A committed replay remains valid after message recall")

            let frames = try await server.rpcFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            let operations = frames.filter { $0["method"] as? String == "messages.sendForward" }
            XCTAssertEqual(operations.count, 2)
            for operation in operations {
                let wire = try XCTUnwrap(operation["params"] as? [String: Any])
                XCTAssertEqual(
                    Set(wire.keys),
                    Set([
                        "clientGeneratedId", "chatId", "threadId", "sourceChatId",
                        "messageIds", "confirmedPlaceholders",
                    ]))
                XCTAssertEqual(wire["clientGeneratedId"] as? String, "forward-operation-unchanged")
                XCTAssertEqual(wire["chatId"] as? String, "9007199254740993")
                XCTAssertEqual(wire["threadId"] as? String, "9007199254740997")
                XCTAssertEqual(wire["sourceChatId"] as? String, "9007199254740995")
                XCTAssertEqual(
                    wire["messageIds"] as? [String], ["9007199254741011", "9007199254741009"])
                XCTAssertEqual(
                    wire["confirmedPlaceholders"] as? [String: String],
                    ["9007199254741011": "pendingAudio", "9007199254741009": "nestedForward"])
            }
            let openings = frames.filter { $0["method"] as? String == "session.open" }
            XCTAssertEqual(openings.count, 2)
            for opening in openings {
                let wire = try XCTUnwrap(opening["params"] as? [String: Any])
                XCTAssertEqual(wire["token"] as? String, "installed")
                XCTAssertEqual(wire["appVersion"] as? String, "forward-test")
            }
            let requests = await server.requests
            XCTAssertEqual(requests.map(\.path), ["/ws", "/ws"])
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testSendForwardPreservesRPCPlaceholderConsentDataWithoutAutomaticRetry() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client: any ChahuaAPIClient = ChahuaClient(
                configuration: .init(baseURL: await server.baseURL), token: "installed")
            await server.setPreviewReply(
                #""error":{"code":1000,"message":"Forwarding requires confirmation","data":{"forwardPlaceholdersById":{"9007199254740993":"pendingAudio","9007199254740995":"nestedForward"}}}"#
            )
            do {
                _ = try await client.sendForward(
                    .init(
                        clientGeneratedId: "consent-operation", chatId: "destination",
                        sourceChatId: "source",
                        messageIds: [
                            MessageID(9_007_199_254_740_993), MessageID(9_007_199_254_740_995),
                        ]))
                XCTFail("A consent response must not be reported as delivery")
            } catch APIError.http(let status, let body) {
                XCTAssertEqual(status, 400)
                let details = try JSONDecoder().decode([String: [String: String]].self, from: body)
                XCTAssertEqual(
                    details,
                    [
                        "forwardPlaceholdersById": [
                            "9007199254740993": "pendingAudio", "9007199254740995": "nestedForward",
                        ]
                    ])
            }
            let frames = try await server.rpcFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            let operations = frames.filter { $0["method"] as? String == "messages.sendForward" }
            XCTAssertEqual(operations.count, 1, "Only the caller may approve and retry a mutation")
            let wire = try XCTUnwrap(operations.first?["params"] as? [String: Any])
            XCTAssertEqual(wire["clientGeneratedId"] as? String, "consent-operation")
            XCTAssertNil(wire["threadId"])
            XCTAssertEqual(wire["confirmedPlaceholders"] as? [String: String], [:])
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testPrivacyExceptionsUseAuthenticatedRPCWithExactKindsAndAtomicClear() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client: any ChahuaAPIClient = ChahuaClient(
                configuration: .init(baseURL: await server.baseURL), token: "installed")
            for kind in PrivacyExceptionKind.allCases {
                await server.setPreviewReply(
                    #""result":{"exceptions":[{"user":{"uid":17,"username":"Ada","gender":0},"share":false}]}"#
                )
                let list = try await client.privacyExceptions(kind: kind)
                XCTAssertEqual(list.exceptions.map(\.id), [17])
                XCTAssertEqual(list.exceptions.map(\.share), [false])
                await server.setPreviewReply(#""result":null"#)
                try await client.clearPrivacyExceptions(kind: kind)
            }
            await server.setPreviewReply(
                #""result":{"friends":[{"user":{"uid":17,"username":"Ada","gender":0},"since":"2026-01-01T00:00:00Z"}]}"#
            )
            let friends = try await client.privacyFriends()
            XCTAssertEqual(friends.friends.map(\.user.uid), [17])
            let frames = try await server.rpcFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            let operations = frames.filter {
                let method = $0["method"] as? String
                return method != "session.open" && method != "session.setAppState"
            }
            XCTAssertEqual(
                operations.compactMap { $0["method"] as? String },
                [
                    "privacy.listExceptions", "privacy.clearExceptions",
                    "privacy.listExceptions", "privacy.clearExceptions", "friends.list",
                ])
            for (operation, kind) in zip(
                operations.prefix(4), ["presence", "presence", "readReceipts", "readReceipts"])
            {
                let params = try XCTUnwrap(operation["params"] as? [String: String])
                XCTAssertEqual(params, ["kind": kind], "No peer direction or pagination is sent")
            }
            for frame in frames where frame["method"] as? String == "session.open" {
                let params = try XCTUnwrap(frame["params"] as? [String: Any])
                XCTAssertEqual(params["token"] as? String, "installed")
            }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testPrivacyExceptionsRejectDeniedAndMalformedListsWithoutDefaults() async throws {
        let server = try await RealtimeLoopbackServer.start()
        let client = ChahuaClient(
            configuration: .init(baseURL: await server.baseURL), token: "installed")
        do {
            await server.setPreviewReply(#""error":{"code":1003,"message":"Forbidden"}"#)
            do {
                try await client.clearPrivacyExceptions(kind: .readReceipts)
                XCTFail("Denied clear must not report success")
            } catch APIError.http(let status, _) {
                XCTAssertEqual(status, 403)
            }
            for body in [
                #""result":{}"#, #""result":{"exceptions":[{"user":{"uid":17,"gender":0}}]}"#,
            ] {
                await server.setPreviewReply(body)
                do {
                    _ = try await client.privacyExceptions(kind: .presence)
                    XCTFail("Malformed lists must not become an empty list or hidden override")
                } catch is DecodingError {}
            }
            let frames = await server.rpcFrames
            XCTAssertEqual(
                frames.filter {
                    String(decoding: $0, as: UTF8.self).contains("privacy.clearExceptions")
                }.count, 1, "Clear is never automatically retried")
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testDraftPreviewUsesAuthenticatedRPCAndPreservesExactChatID() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client = ChahuaClient(
                configuration: .init(
                    baseURL: URL(
                        string: await server.baseURL.absoluteString + "api/?ignored=secret")!,
                    appVersion: "preview-test"),
                token: "installed")
            let previews = try await client.previewLinks(
                chatID: "9007199254740995", urls: ["https://example.com/article"])
            XCTAssertEqual(previews.first?.title, "Article")
            let requests = await server.requests
            XCTAssertEqual(requests.map(\.path), ["/api/ws"])
            let frames = try await server.rpcFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            XCTAssertEqual(
                frames.compactMap { $0["method"] as? String },
                ["session.open", "session.setAppState", "messages.previewLinks"])
            let open = try XCTUnwrap(frames[0]["params"] as? [String: Any])
            XCTAssertEqual(open["token"] as? String, "installed")
            XCTAssertEqual(open["appVersion"] as? String, "preview-test")
            XCTAssertEqual(open["protocolVersion"] as? Int, 1)
            let state = try XCTUnwrap(frames[1]["params"] as? [String: Any])
            XCTAssertEqual(state["state"] as? String, "inactive")
            let params = try XCTUnwrap(frames[2]["params"] as? [String: Any])
            XCTAssertEqual(params["chatId"] as? String, "9007199254740995")
            XCTAssertEqual(params["urls"] as? [String], ["https://example.com/article"])
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testProfileLookupUsesExactNumericUIDAndPreservesNotFound() async throws {
        let server = try await RealtimeLoopbackServer.start()
        defer { Task { await server.stop() } }
        let client: any ChahuaAPIClient = ChahuaClient(
            configuration: .init(baseURL: await server.baseURL), token: "installed")
        await server.setPreviewReply(#""result":{"uid":42,"username":"Ada","gender":0}"#)
        let user = try await client.userProfile(uid: 42)
        XCTAssertEqual(user.uid, 42)
        XCTAssertEqual(user.username, "Ada")
        let frames = try await server.rpcFrames.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
        }
        let request = try XCTUnwrap(frames.last)
        XCTAssertEqual(request["method"] as? String, "users.get")
        XCTAssertEqual(request["params"] as? [String: Int], ["uid": 42])
        let profile = try await client.profileDetails(uid: 42, groupID: "9007199254740993")
        XCTAssertEqual(profile.member, user)
        XCTAssertNil(profile.groupMembership)
        XCTAssertNil(profile.commonGroupCount)
        let membershipFrame = await server.rpcFrames.last
        let membershipRequest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(membershipFrame)) as? [String: Any])
        let params = try XCTUnwrap(membershipRequest["params"] as? [String: Any])
        XCTAssertEqual(params["uid"] as? Int, 42)
        XCTAssertEqual(params["groupId"] as? String, "9007199254740993")
        await server.setPreviewReply(#""error":{"code":1004,"message":"Not found"}"#)
        do {
            _ = try await client.userProfile(uid: -1)
            XCTFail("Missing users must return not found.")
        } catch APIError.http(let status, _) {
            XCTAssertEqual(status, 404)
        }
    }

    func testDraftPreviewDeadlineClosesUnansweredRPC() async throws {
        let server = try await RealtimeLoopbackServer.start()
        await server.setPreviewReply(nil)
        let client = ChahuaClient(
            configuration: .init(baseURL: await server.baseURL, requestTimeout: 1),
            token: "installed")
        do {
            _ = try await client.previewLinks(chatID: "1", urls: ["https://example.com/article"])
            XCTFail("An unanswered preview must time out")
        } catch APIError.transport(let error) {
            XCTAssertEqual(error.code, .timedOut)
        } catch let error as URLError {
            // URLSession may win the deadline race when the socket is closed.
            XCTAssertTrue(error.code == .cancelled || error.code == .timedOut)
        } catch {
            await server.stop()
            throw error
        }
        let frames = await server.rpcFrames
        XCTAssertTrue(
            frames.contains {
                String(decoding: $0, as: UTF8.self).contains("messages.previewLinks")
            })
        await server.stop()
    }

    func testDraftPreviewDoesNotDecodeRPCFailureAsPreviewContent() async throws {
        let server = try await RealtimeLoopbackServer.start()
        await server.setPreviewReply(#""error":{"code":1003,"message":"Forbidden"}"#)
        let client = ChahuaClient(
            configuration: .init(baseURL: await server.baseURL), token: "installed")
        do {
            _ = try await client.previewLinks(chatID: "1", urls: ["https://example.com/article"])
            XCTFail("A denied preview must not yield content")
        } catch APIError.http(let status, _) {
            XCTAssertEqual(status, 403)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    func testStickerSearchIncludesEmojiTermsAndAcceptsFavoritesWithoutAPack() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client = ChahuaClient(
                configuration: .init(baseURL: await server.baseURL), token: "installed")
            await server.setPreviewReply(#""result":{"emojis":["🍵"],"maxAgeSeconds":120}"#)
            let shortcuts = try await client.stickerSearchShortcuts()
            XCTAssertEqual(shortcuts.maxAgeSeconds, 120)
            await server.setPreviewReply(
                #""result":{"stickers":[{"id":"9007199254740993","packId":null,"name":"Tea","emoji":"","createdAt":"2026-09-01T01:02:03Z","isFavorited":true,"media":{"id":"media","url":"https://cdn.example/sticker.webp","contentType":"image/webp","size":5}}],"hasMore":false}"#
            )
            let response = try await client.searchStickers(
                query: "tea", emojis: shortcuts.emojis, limit: 40, offset: 0)
            let favorite = try XCTUnwrap(response.stickers.first)
            XCTAssertEqual(favorite.id, "9007199254740993")
            XCTAssertNil(favorite.packId)
            XCTAssertEqual(favorite.sticker.preview.caption, "Tea")
            let frames = try await server.rpcFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            let search = try XCTUnwrap(
                frames.first { $0["method"] as? String == "stickers.search" })
            let params = try XCTUnwrap(search["params"] as? [String: Any])
            XCTAssertEqual(params["q"] as? String, "tea")
            XCTAssertEqual(params["emojis"] as? [String], ["🍵"])
            XCTAssertEqual(params["limit"] as? Int, 40)
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testMessageStickerConversionUsesAuthenticatedRPCWithExactSourceIDs() async throws {
        let server = try await RealtimeLoopbackServer.start()
        await server.setPreviewReply(
            #""result":{"id":"sticker","emoji":"😊","createdAt":"2026-09-01T01:02:03Z","isFavorited":false,"media":{"id":"media","url":"https://cdn.example/sticker.webp","contentType":"image/webp","size":5}}"#
        )
        do {
            let client = ChahuaClient(
                configuration: .init(baseURL: await server.baseURL), token: "installed")
            let sticker = try await client.createStickerFromMessage(
                packID: "9007199254740993", chatID: "9007199254740995",
                messageID: MessageID(9_007_199_254_740_997), emoji: "😊", name: "Smile")
            XCTAssertEqual(sticker.id, "sticker")
            let frames = try await server.rpcFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            XCTAssertEqual(
                frames.compactMap { $0["method"] as? String },
                ["session.open", "session.setAppState", "stickers.createFromMessage"])
            let params = try XCTUnwrap(frames[2]["params"] as? [String: Any])
            XCTAssertEqual(params["packId"] as? String, "9007199254740993")
            XCTAssertEqual(params["chatId"] as? String, "9007199254740995")
            XCTAssertEqual(params["messageId"] as? String, "9007199254740997")
            XCTAssertEqual(params["emoji"] as? String, "😊")
            XCTAssertEqual(params["name"] as? String, "Smile")
            XCTAssertNil(params["description"])
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testMessageStickerConversionPreservesDefiniteSourceAndPermissionRejections() async throws {
        for (code, expectedStatus) in [
            (1000, 400), (1003, 403), (1004, 404), (1009, 409), (1013, 413),
        ] {
            let server = try await RealtimeLoopbackServer.start()
            await server.setPreviewReply("\"error\":{\"code\":\(code),\"message\":\"Rejected\"}")
            let client = ChahuaClient(
                configuration: .init(baseURL: await server.baseURL), token: "installed")
            do {
                _ = try await client.createStickerFromMessage(
                    packID: "1", chatID: "2", messageID: MessageID(3), emoji: "😊", name: nil)
                XCTFail("A rejected conversion must not report success")
            } catch APIError.http(let status, _) {
                XCTAssertEqual(status, expectedStatus)
            } catch {
                await server.stop()
                throw error
            }
            let frames = await server.rpcFrames
            XCTAssertEqual(
                frames.filter {
                    String(decoding: $0, as: UTF8.self).contains("stickers.createFromMessage")
                }.count, 1, "A sticker mutation must never automatically retry")
            await server.stop()
        }
    }

    func testOpeningUsesInstalledJWTAndPreservesAPIPrefixWithoutTicketOrRefresh() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let baseURL = await server.baseURL
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(
                    baseURL: URL(
                        string: baseURL.absoluteString + "api/?inherited=secret#fragment")!,
                    userAgent: "RealtimeTests"
                ), token: "installed")
            let connection = try await client.openRealtimeConnection()
            try await connection.sendAppState(.inactive)
            try await connection.sendPing(state: .inactive)
            guard case .pong = try await connection.receive() else {
                return XCTFail("Expected first pong")
            }
            let requests = await server.requests
            XCTAssertEqual(requests.map(\.path), ["/api/ws"])
            XCTAssertEqual(requests.first?.headers["user-agent"], "RealtimeTests")
            XCTAssertNil(requests.first?.headers["authorization"])
            let frames = await server.authentications
            XCTAssertEqual(frames, ["installed"])
            let wireFrames = await server.clientFrames
            XCTAssertEqual(
                wireFrames,
                [
                    .init(type: "auth", ticket: "installed", state: nil, messageSync: 1),
                    .init(type: "appState", ticket: nil, state: "inactive"),
                    .init(type: "ping", ticket: nil, state: "inactive"),
                ])
            await connection.close()
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testPresenceTransitionsAndHeartbeatsRetainAuthenticatedSocket() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL),
                token: "installed")
            let connection = try await client.openRealtimeConnection()
            let states: [RealtimeAppState] = [.active, .inactive, .active]
            for state in states {
                try await connection.sendAppState(state)
                try await connection.sendPing(state: state)
                guard case .pong = try await connection.receive() else {
                    return XCTFail("Expected heartbeat pong")
                }
            }
            let frames = await server.clientFrames
            XCTAssertEqual(
                frames,
                [
                    .init(type: "auth", ticket: "installed", state: nil, messageSync: 1),
                    .init(type: "appState", ticket: nil, state: "active"),
                    .init(type: "ping", ticket: nil, state: "active"),
                    .init(type: "appState", ticket: nil, state: "inactive"),
                    .init(type: "ping", ticket: nil, state: "inactive"),
                    .init(type: "appState", ticket: nil, state: "active"),
                    .init(type: "ping", ticket: nil, state: "active"),
                ])
            let requests = await server.requests
            XCTAssertEqual(requests.map(\.path), ["/ws"])
            await connection.close()
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testWatchPresenceSendsExactFlatFramesAndEmptyUnsubscribe() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL),
                token: "installed")
            let connection = try await client.openRealtimeConnection()
            try await connection.sendWatchPresence(
                requestID: UInt64.max, userIDs: [7, Int32.max],
                chatIDs: ["9223372036854775807"])
            try await connection.sendWatchPresence(requestID: 0, userIDs: [], chatIDs: [])
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive() else {
                return XCTFail("Expected heartbeat pong")
            }
            let frames = await server.clientFrames
            XCTAssertEqual(
                frames,
                [
                    .init(type: "auth", ticket: "installed", state: nil, messageSync: 1),
                    .init(
                        type: "watchPresence", ticket: nil, state: nil,
                        requestId: UInt64.max, userIds: [7, Int32.max],
                        chatIds: ["9223372036854775807"]),
                    .init(
                        type: "watchPresence", ticket: nil, state: nil,
                        requestId: 0, userIds: [], chatIds: []),
                    .init(type: "ping", ticket: nil, state: "active"),
                ])
            await connection.close()
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testConversationWatchesSendFlatSelectorsExactIDsAndCancellation() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL),
                token: "installed")
            let connection = try await client.openRealtimeConnection()
            let scope = [
                ConversationRef(
                    chatId: "9223372036854775807", threadId: MessageID(9_007_199_254_740_993)),
                ConversationRef(chatId: "42"),
            ]
            let views = [
                ConversationView(
                    key: "custom",
                    selector: .init(
                        archived: false, categories: [.group, .groupThread],
                        exclude: [.init(chatId: "43")], include: scope))
            ]
            try await connection.sendWatchConversationUnread(
                requestID: UInt32.max, views: views, appBadge: true)
            try await connection.sendWatchConversationStates(requestID: 7, conversations: scope)
            try await connection.sendWatchConversationUnread(
                requestID: 0, views: [], appBadge: false)
            try await connection.sendWatchConversationStates(requestID: 8, conversations: [])
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive() else {
                return XCTFail("Expected heartbeat pong")
            }
            let frames = await server.clientFrames
            XCTAssertEqual(
                frames,
                [
                    .init(type: "auth", ticket: "installed", state: nil, messageSync: 1),
                    .init(
                        type: "watchConversationUnread", ticket: nil, state: nil,
                        requestId: UInt64(UInt32.max), views: views, appBadge: true),
                    .init(
                        type: "watchConversationStates", ticket: nil, state: nil,
                        requestId: 7, conversations: scope),
                    .init(
                        type: "watchConversationUnread", ticket: nil, state: nil,
                        requestId: 0, views: [], appBadge: false),
                    .init(
                        type: "watchConversationStates", ticket: nil, state: nil,
                        requestId: 8, conversations: []),
                    .init(type: "ping", ticket: nil, state: "active"),
                ])
            await connection.close()
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testRefreshAndReconnectShareNewCredentialWithoutAdditionalRefresh() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL), token: "expired")
            _ = try await client.me()
            let first = try await client.openRealtimeConnection()
            try await first.sendAppState(.active)
            try await first.sendPing(state: .active)
            guard case .pong = try await first.receive() else { return XCTFail("Expected pong") }
            await first.close()
            let second = try await client.openRealtimeConnection()
            try await second.sendAppState(.inactive)
            try await second.sendPing(state: .inactive)
            guard case .pong = try await second.receive() else { return XCTFail("Expected pong") }
            await second.close()
            let requests = await server.requests
            XCTAssertEqual(
                requests.map(\.path), ["/users/me", "/auth/refresh", "/users/me", "/ws", "/ws"])
            XCTAssertEqual(requests[2].headers["authorization"], "Bearer refreshed")
            let auth = await server.authentications
            XCTAssertEqual(auth, ["refreshed", "refreshed"])
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testOldHeldRefreshCannotOverwriteNewAuthenticatedAccount() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            await server.holdRefresh()
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL), token: "expired")
            let oldRequest = Task { try await client.me() }
            await server.waitForHeldRefresh()
            _ = try await client.authenticate(candidateJWT: "account-B")
            await server.releaseRefresh()
            do {
                _ = try await oldRequest.value
                XCTFail("The replaced account must not return an HTTP result")
            } catch is CancellationError {}
            _ = try await client.me()
            let connection = try await client.openRealtimeConnection()
            try await connection.sendAppState(.active)
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive() else {
                return XCTFail("Expected pong")
            }
            let requests = await server.requests
            XCTAssertEqual(requests.filter { $0.path == "/auth/refresh" }.count, 1)
            XCTAssertEqual(
                requests.last { $0.path == "/users/me" }?.headers["authorization"],
                "Bearer account-B")
            let auth = await server.authentications
            XCTAssertEqual(auth, ["account-B"])
            await connection.close()
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testMessageSyncTicketControlsAndEvents() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            await server.setFrames([
                .string(#"{"type":"messageSyncHello","payload":{"version":1}}"#),
                .string(
                    #"{"type":"messageSyncBatch","payload":{"chatId":"42","from":"a","to":"b","changes":[{"kind":"delete","messageId":"9007199254740993"},{"kind":"delete","messageId":"4","threadRootId":null},{"kind":"upsert","appeared":true,"message":{"id":"5","chatId":"42","clientGeneratedId":"c","messageType":"text","sender":{"uid":1,"gender":0},"createdAt":"2026-09-01T00:00:00Z","isEdited":false,"isDeleted":false,"hasAttachments":false,"attachments":[],"reactions":[],"message":"received"}}]}}"#
                ),
                .string(#"{"type":"messageSyncReady","payload":{"chatId":"42","cursor":"b"}}"#),
                .string(
                    #"{"type":"messageSyncReset","payload":{"chatId":"42","cursor":"c","reason":"futureReason"}}"#
                ),
                .string(#"{"type":"messageSyncRevoked","payload":{"chatId":"43"}}"#),
                .string(
                    #"{"type":"messageSyncPageResult","payload":{"requestId":4294967296,"chatId":"42","at":"c","page":{"messages":[]}}}"#
                ),
                .string(#"{"type":"messageSyncResumed","payload":{}}"#),
                .string(
                    #"{"type":"threadDiscoverySnapshot","payload":{"chatId":"42","requestId":4294967296,"at":"c","serverNow":"2026-09-01T00:00:00Z","items":[{"threadRootId":"9007199254740993","rootPreview":null,"replyCount":3,"activity":{"lastReplyAt":"2026-09-01T00:00:00Z","activeUntil":"2026-09-01T00:05:00Z"}}]}}"#
                ),
                .string(
                    #"{"type":"messageSyncBatch","payload":{"chatId":"42","from":"c","changes":[]}}"#
                ),
            ])
            let client = ChahuaClient(
                configuration: .init(baseURL: await server.baseURL), token: "installed")
            let connection = try await client.openRealtimeConnection()
            let requestID: UInt64 = 4_294_967_296
            try await connection.sendMessageSyncResume(
                chats: [.init(chatID: "42", cursor: "a"), .init(chatID: "43")], last: true,
                priorityChatID: "42", threadDiscoveryChatID: "42")
            try await connection.sendMessageSyncPage(
                requestID: requestID, chatID: "42",
                query: .init(around: MessageID(9_007_199_254_740_993), max: 50, threadID: "44"))
            try await connection.sendThreadDiscoverySnapshot(
                requestID: requestID, chatID: "42", stop: false)
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive(),
                case .messageSyncHello(1) = try await connection.receive(),
                case .messageSyncBatch(let batch) = try await connection.receive(),
                case .messageSyncReady(chatID: "42", cursor: "b") = try await connection.receive(),
                case .messageSyncReset(chatID: "42", cursor: "c", reason: .invalidCursor) =
                    try await connection.receive(),
                case .messageSyncRevoked(chatID: "43") = try await connection.receive(),
                case .messageSyncPageResult(let page) = try await connection.receive(),
                case .messageSyncResumed = try await connection.receive(),
                case .threadDiscoverySnapshot(let snapshot) = try await connection.receive()
            else { throw APIError.unexpectedResponse }
            XCTAssertEqual(snapshot.items.first?.id, MessageID(9_007_199_254_740_993))
            XCTAssertEqual(
                snapshot.items.first?.activity.activeUntil.timeIntervalSince(snapshot.serverNow),
                300)
            XCTAssertEqual(batch.from, "a")
            XCTAssertEqual(batch.to, "b")
            XCTAssertEqual(batch.changes.count, 3)
            guard case .delete(let id, nil) = batch.changes[0],
                case .delete(_, nil) = batch.changes[1],
                case .upsert(let message, true) = batch.changes[2]
            else { throw APIError.unexpectedResponse }
            XCTAssertEqual(id, MessageID(9_007_199_254_740_993))
            XCTAssertEqual(message.message, "received")
            XCTAssertEqual(page.requestID, requestID)
            XCTAssertEqual(page.at, "c")
            XCTAssertEqual(page.page?.messages, [])
            let wire = try await server.syncFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            XCTAssertEqual(wire.count, 3)
            XCTAssertEqual(
                Set(wire[0].keys),
                ["type", "chats", "last", "priorityChatId", "threadDiscoveryChatId"])
            XCTAssertEqual(wire[0]["threadDiscoveryChatId"] as? String, "42")
            XCTAssertEqual(wire[2]["type"] as? String, "threadDiscoverySnapshot")
            XCTAssertEqual(wire[2]["requestId"] as? UInt64, requestID)
            XCTAssertEqual(wire[2]["chatId"] as? String, "42")
            XCTAssertEqual(wire[2]["stop"] as? Bool, false)
            XCTAssertEqual(wire[0]["type"] as? String, "messageSyncResume")
            XCTAssertEqual(
                wire[0]["chats"] as? [[String: String]],
                [["chatId": "42", "cursor": "a"], ["chatId": "43"]])
            XCTAssertEqual(wire[0]["last"] as? Bool, true)
            XCTAssertEqual(wire[0]["priorityChatId"] as? String, "42")
            XCTAssertEqual(
                Set(wire[1].keys), ["type", "requestId", "chatId", "threadId", "around", "max"])
            XCTAssertEqual(wire[1]["type"] as? String, "messageSyncPage")
            XCTAssertEqual(wire[1]["requestId"] as? UInt64, requestID)
            XCTAssertEqual(wire[1]["chatId"] as? String, "42")
            XCTAssertEqual(wire[1]["threadId"] as? String, "44")
            XCTAssertEqual(wire[1]["around"] as? String, "9007199254740993")
            XCTAssertEqual(wire[1]["max"] as? Int, 50)
            do {
                _ = try await connection.receive()
                XCTFail("A known sync event with a missing checkpoint must fail.")
            } catch is DecodingError {}
            await connection.close()
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testTicketUnreadSyncOptInRetainsMessageSyncAndDecodesConfirmation() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            await server.setFrames([
                .string(#"{"type":"messageSyncHello","payload":{"version":1}}"#),
                .string(#"{"type":"unreadSyncHello","payload":{"version":1}}"#),
            ])
            let client: any RealtimeConnectionProviding = ChahuaClient(
                configuration: .init(baseURL: await server.baseURL), token: "installed")
            let connection = try await client.openRealtimeConnection(unreadSync: 1)
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive(),
                case .messageSyncHello(1) = try await connection.receive(),
                case .unreadSyncHello(1) = try await connection.receive()
            else { throw APIError.unexpectedResponse }
            let frames = await server.clientFrames
            XCTAssertEqual(
                frames.first,
                .init(
                    type: "auth", ticket: "installed", state: nil, messageSync: 1, unreadSync: 1))
            await connection.close()
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testPresenceSnapshotsReachConsumerAndMalformedSnapshotClosesConnection() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            await server.setFrames([
                .string(
                    #"{"type":"presenceSnapshot","payload":{"requestId":12,"users":[{"uid":7,"online":true}],"groups":[{"chatId":"9223372036854775807","memberCount":5,"onlineCount":2}]}}"#
                ),
                .string(#"{"type":"presenceSnapshot","payload":{"users":[]}}"#),
            ])
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL),
                token: "installed")
            let connection = try await client.openRealtimeConnection()
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive() else {
                return XCTFail("Expected pong")
            }
            guard case .presenceSnapshot(let snapshot) = try await connection.receive() else {
                return XCTFail("Expected typed presence snapshot")
            }
            XCTAssertEqual(snapshot.requestId, 12)
            XCTAssertEqual(snapshot.users, [UserPresenceResponse(uid: 7, online: true)])
            XCTAssertEqual(
                snapshot.groups,
                [
                    GroupPresenceResponse(
                        chatId: "9223372036854775807", memberCount: 5, onlineCount: 2)
                ])
            do {
                _ = try await connection.receive()
                XCTFail("Malformed known snapshot must fail")
            } catch is DecodingError {}
            do {
                _ = try await connection.receive()
                XCTFail("Malformed snapshot must close the connection")
            } catch is CancellationError {}
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testUnknownAndUnhandledFramesDoNotInterruptLaterEventsButMalformedKnownFrameFails()
        async throws
    {
        let server = try await RealtimeLoopbackServer.start()
        do {
            await server.setFrames([
                .string(#"{"type":"friendshipRemoved","payload":{"actorUid":8}}"#),
                .data(Data(#"{"type":"futureFeature","payload":false}"#.utf8)),
                .string(
                    #"{"type":"message","payload":{"id":"9007199254740993","chatId":"42","clientGeneratedId":"c","messageType":"text","sender":{"uid":1,"gender":0},"createdAt":"2026-09-01T00:00:00Z","isEdited":false,"isDeleted":false,"hasAttachments":false,"attachments":[],"reactions":[],"message":"received"}}"#
                ),
                .string(#"{"type":"reactionUpdated","payload":{}}"#),
            ])
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL),
                token: "installed")
            let connection = try await client.openRealtimeConnection()
            try await connection.sendAppState(.active)
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive() else {
                return XCTFail("Expected pong")
            }
            guard case .friendshipRemoved(let payload) = try await connection.receive() else {
                return XCTFail("Expected typed no-op")
            }
            XCTAssertEqual(payload.actorUid, 8)
            guard case .unknown(let type) = try await connection.receive() else {
                return XCTFail("Expected future event")
            }
            XCTAssertEqual(type, "futureFeature")
            guard case .message(let message) = try await connection.receive() else {
                return XCTFail("Expected message")
            }
            XCTAssertEqual(message.message, "received")
            do {
                _ = try await connection.receive()
                XCTFail("Invalid known payload must fail")
            } catch is DecodingError {}
            do {
                _ = try await connection.receive()
                XCTFail("Protocol failure must close the connection")
            } catch is CancellationError {}
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testNonJSONBinaryFrameFailsConnection() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            await server.setFrames([.data(Data([0xff, 0xfe]))])
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL),
                token: "installed")
            let connection = try await client.openRealtimeConnection()
            try await connection.sendAppState(.active)
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive() else {
                return XCTFail("Expected pong")
            }
            do {
                _ = try await connection.receive()
                XCTFail("Non-UTF8 binary frame must fail")
            } catch APIError.unexpectedResponse {}
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testCancellingReceiveUnblocksAndClosesConnection() async throws {
        let server = try await RealtimeLoopbackServer.start()
        do {
            let client = ChahuaClient(
                configuration: ChahuaConfiguration(baseURL: await server.baseURL),
                token: "installed")
            let connection = try await client.openRealtimeConnection()
            try await connection.sendAppState(.active)
            try await connection.sendPing(state: .active)
            guard case .pong = try await connection.receive() else {
                return XCTFail("Expected pong")
            }
            let pending = Task { try await connection.receive() }
            pending.cancel()
            do {
                _ = try await pending.value
                XCTFail("A cancelled receive must unblock")
            } catch is CancellationError {}
            do {
                _ = try await connection.receive()
                XCTFail("Cancellation must close the underlying socket")
            } catch is CancellationError {}
            await connection.close()
            await connection.close()
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}

/// A real, loopback-only HTTP/WebSocket peer. It has no ticket endpoint.
private actor RealtimeLoopbackServer {
    struct Request: Sendable {
        let path: String
        let headers: [String: String]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "ChahuaAPI.RealtimeLoopback")
    private var connections: [NWConnection] = []
    private(set) var requests: [Request] = []
    private(set) var authentications: [String] = []
    private(set) var clientFrames: [ClientFrame] = []
    private(set) var rpcFrames: [Data] = []
    private(set) var syncFrames: [Data] = []
    private var previewReply: String? =
        #""result":[{"url":"https://example.com/article","status":"ready","title":"Article"}]"#
    private var frames: [URLSessionWebSocketTask.Message] = []
    private var holdsRefresh = false
    private var heldRefresh: CheckedContinuation<Void, Never>?
    private var refreshWaiter: CheckedContinuation<Void, Never>?

    private init(listener: NWListener) { self.listener = listener }

    static func start() async throws -> RealtimeLoopbackServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let server = RealtimeLoopbackServer(listener: listener)
        listener.newConnectionHandler = { connection in
            Task { await server.accept(connection) }
        }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "ChahuaAPI.RealtimeListener"))
        }
        return server
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/")! }

    func setFrames(_ frames: [URLSessionWebSocketTask.Message]) { self.frames = frames }
    func setPreviewReply(_ reply: String?) {
        previewReply = reply
    }
    func holdRefresh() { holdsRefresh = true }
    func waitForHeldRefresh() async {
        if heldRefresh != nil { return }
        await withCheckedContinuation { refreshWaiter = $0 }
    }
    func releaseRefresh() {
        holdsRefresh = false
        heldRefresh?.resume()
        heldRefresh = nil
    }
    func stop() {
        releaseRefresh()
        listener.cancel()
        for connection in connections { connection.cancel() }
        connections.removeAll()
    }

    private func accept(_ connection: NWConnection) async {
        connections.append(connection)
        connection.start(queue: queue)
        let wire = LoopbackWire(connection: connection)
        do {
            let request = try await wire.readRequest()
            requests.append(request)
            // The nested backend upgrade route is /ws, not /ws/.
            if request.path == "/ws" || request.path == "/api/ws" {
                guard let key = request.headers["sec-websocket-key"] else {
                    throw APIError.unexpectedResponse
                }
                let digest = Insecure.SHA1.hash(
                    data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
                let accept = Data(digest).base64EncodedString()
                try await wire.send(
                    Data(
                        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                            .utf8))
                let (authOpcode, authData) = try await wire.readFrame()
                if let rpc = try? JSONDecoder().decode(PreviewRPCFrame.self, from: authData) {
                    guard authOpcode == 1, rpc.method == "session.open" else {
                        throw APIError.unexpectedResponse
                    }
                    rpcFrames.append(authData)
                    try await wire.sendFrame(
                        opcode: 1,
                        data: Data(
                            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"authenticated":true}}"#
                                .utf8))
                    while true {
                        let (opcode, data) = try await wire.readFrame()
                        if opcode == 8 { break }
                        let frame = try JSONDecoder().decode(PreviewRPCFrame.self, from: data)
                        rpcFrames.append(data)
                        if frame.method == "messages.previewLinks"
                            || frame.method == "users.get"
                            || frame.method == "messages.sendForward"
                            || frame.method == "stickers.createFromMessage"
                            || frame.method == "stickers.search"
                            || frame.method == "stickers.searchShortcuts"
                            || frame.method == "privacy.listExceptions"
                            || frame.method == "privacy.clearExceptions"
                            || frame.method == "friends.list",
                            let previewReply
                        {
                            try await wire.sendFrame(
                                opcode: 1,
                                data: Data("{\"jsonrpc\":\"2.0\",\"id\":2,\(previewReply)}".utf8))
                        }
                    }
                    connection.cancel()
                    return
                }
                let auth = try JSONDecoder().decode(ClientFrame.self, from: authData)
                let authObject = try JSONSerialization.jsonObject(with: authData) as? [String: Any]
                guard authOpcode == 1, auth.type == "auth", let ticket = auth.ticket,
                    (authObject?["unreadSync"] != nil) == (auth.unreadSync != nil)
                else {
                    throw APIError.unexpectedResponse
                }
                authentications.append(ticket)
                clientFrames.append(auth)
                var sentEvents = false
                while true {
                    let (opcode, data) = try await wire.readFrame()
                    if opcode == 8 { break }
                    let frame = try JSONDecoder().decode(ClientFrame.self, from: data)
                    if ["messageSyncResume", "messageSyncPage", "threadDiscoverySnapshot"].contains(
                        frame.type)
                    {
                        guard opcode == 1 else { throw APIError.unexpectedResponse }
                        syncFrames.append(data)
                        continue
                    }
                    if frame.type == "watchPresence" {
                        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                        guard opcode == 1, let object,
                            Set(object.keys) == Set(["type", "requestId", "userIds", "chatIds"]),
                            frame.requestId != nil, frame.userIds != nil, frame.chatIds != nil
                        else { throw APIError.unexpectedResponse }
                        clientFrames.append(frame)
                        continue
                    }
                    if frame.type == "watchConversationUnread"
                        || frame.type == "watchConversationStates"
                    {
                        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                        let expectedKeys: Set<String> =
                            frame.type == "watchConversationUnread"
                            ? ["type", "requestId", "views", "appBadge"]
                            : ["type", "requestId", "conversations"]
                        guard opcode == 1, let object, Set(object.keys) == expectedKeys,
                            let requestId = frame.requestId, requestId <= UInt32.max
                        else { throw APIError.unexpectedResponse }
                        if frame.type == "watchConversationUnread" {
                            guard frame.views != nil, frame.appBadge != nil else {
                                throw APIError.unexpectedResponse
                            }
                        } else {
                            guard frame.conversations != nil else {
                                throw APIError.unexpectedResponse
                            }
                        }
                        clientFrames.append(frame)
                        continue
                    }
                    guard opcode == 1, frame.state == "active" || frame.state == "inactive",
                        frame.type == "appState" || frame.type == "ping"
                    else { throw APIError.unexpectedResponse }
                    clientFrames.append(frame)
                    guard frame.type == "ping" else { continue }
                    try await wire.sendFrame(opcode: 1, data: Data(#"{"type":"pong"}"#.utf8))
                    if !sentEvents {
                        sentEvents = true
                        for event in frames {
                            switch event {
                            case .string(let text):
                                try await wire.sendFrame(opcode: 1, data: Data(text.utf8))
                            case .data(let data): try await wire.sendFrame(opcode: 2, data: data)
                            @unknown default: throw APIError.unexpectedResponse
                            }
                        }
                    }
                }
            } else if request.path == "/auth/refresh" {
                if holdsRefresh {
                    await withCheckedContinuation { continuation in
                        heldRefresh = continuation
                        refreshWaiter?.resume()
                        refreshWaiter = nil
                    }
                }
                try await wire.respond(status: 200, body: #"{"token":"refreshed"}"#)
            } else if request.path == "/users/me" {
                if request.headers["authorization"] == "Bearer expired" {
                    try await wire.respond(status: 401, body: "")
                } else {
                    try await wire.respond(
                        status: 200,
                        body:
                            #"{"uid":1,"username":"fixture","gender":0,"stickerPackOrder":[],"permissions":[]}"#
                    )
                }
            } else {
                try await wire.respond(status: 404, body: "")
            }
        } catch {
            // Cancellation, closed clients and malformed client frames terminate only this peer.
        }
        connection.cancel()
    }

    private struct PreviewRPCFrame: Decodable {
        let method: String
    }

    struct ClientFrame: Decodable, Equatable, Sendable {
        let type: String
        let ticket: String?
        let state: String?
        var messageSync: Int? = nil
        var unreadSync: Int? = nil
        var requestId: UInt64? = nil
        var userIds: [Int32]? = nil
        var chatIds: [String]? = nil
        var views: [ConversationView]? = nil
        var appBadge: Bool? = nil
        var conversations: [ConversationRef]? = nil
    }
}

/// Each wire belongs to exactly one server request task.
private final class LoopbackWire: @unchecked Sendable {
    private let connection: NWConnection
    private var buffer = Data()
    private var offset = 0

    init(connection: NWConnection) { self.connection = connection }

    private func read(_ count: Int) async throws -> Data {
        while buffer.count - offset < count {
            let chunk = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Data, any Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                    data, _, complete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if complete {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: APIError.unexpectedResponse)
                    }
                }
            }
            if offset > 0 {
                buffer.removeFirst(offset)
                offset = 0
            }
            buffer.append(chunk)
        }
        let start = buffer.startIndex + offset
        let result = buffer.subdata(in: start..<start + count)
        offset += count
        return result
    }

    func readRequest() async throws -> RealtimeLoopbackServer.Request {
        var header = Data()
        while !header.suffix(4).elementsEqual([13, 10, 13, 10]) {
            guard header.count < 16384 else { throw APIError.unexpectedResponse }
            header.append(try await read(1))
        }
        let lines = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")
        guard let path = lines.first?.split(separator: " ").dropFirst().first else {
            throw APIError.unexpectedResponse
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        return .init(path: String(path), headers: headers)
    }

    func readFrame() async throws -> (UInt8, Data) {
        let header = try await read(2)
        let opcode = header[0] & 0x0f
        let masked = header[1] & 0x80 != 0
        var length = Int(header[1] & 0x7f)
        guard length != 127 else { throw APIError.unexpectedResponse }
        if length == 126 {
            let bytes = try await read(2)
            length = Int(bytes[0]) << 8 | Int(bytes[1])
        }
        let mask = masked ? try await read(4) : Data()
        var data = try await read(length)
        if masked { for index in data.indices { data[index] ^= mask[index % 4] } }
        return (opcode, data)
    }

    func sendFrame(opcode: UInt8, data: Data) async throws {
        var frame = Data([0x80 | opcode])
        if data.count < 126 {
            frame.append(UInt8(data.count))
        } else {
            frame.append(contentsOf: [126, UInt8(data.count >> 8), UInt8(data.count & 0xff)])
        }
        frame.append(data)
        try await send(frame)
    }

    func respond(status: Int, body: String) async throws {
        try await send(
            Data(
                "HTTP/1.1 \(status) Response\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    .utf8))
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
        }
    }
}
