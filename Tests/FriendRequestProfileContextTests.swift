import ChahuaAPI
import XCTest

@testable import chahua_apple

@MainActor
final class FriendRequestProfileContextTests: XCTestCase {
    func testSharedInboxTracksSocketDecisionsAndDoesNotChangeBadges() async throws {
        let pending = try request()
        func response(_ requests: [FriendRequest]) throws -> FriendRequestsResponse {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let rows = String(decoding: try encoder.encode(requests), as: UTF8.self)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(
                FriendRequestsResponse.self, from: Data("{\"requests\":\(rows)}".utf8))
        }
        let api = FakeChatAPI()
        await api.setFriendRequestsResponse(try response([pending]))
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        store.currentUserProfile = try profile(uid: 1)
        defer { store.reset() }
        await store.friendRequestInbox.load()
        XCTAssertEqual(store.friendRequestInbox.requests.map(\.id), [pending.id])
        let badgeCount = store.state.unreadBadgeCount()

        await api.setFriendRequestsResponse(try response([]))
        await store.applyRealtimeEvent(
            .friendRequestResolved(.init(requestId: pending.id, status: .accepted, byUid: 2)),
            currentUserID: 1)
        await store.friendRequestInbox.load()
        XCTAssertTrue(store.friendRequestInbox.requests.isEmpty)

        await api.setFriendRequestsResponse(try response([pending]))
        await store.applyRealtimeEvent(
            .friendRequestReceived(.init(fromUid: 2)), currentUserID: 1)
        await store.friendRequestInbox.load()
        XCTAssertEqual(store.friendRequestInbox.requests.map(\.id), [pending.id])
        XCTAssertEqual(store.state.unreadBadgeCount(), badgeCount)
        let queries = await api.friendRequestArchivedQueries
        XCTAssertTrue(queries.allSatisfy { !$0 }, "The shared inbox never loads history")
        store.reset()
        XCTAssertTrue(store.friendRequestInbox.requests.isEmpty)
        await store.friendRequestInbox.load()
        XCTAssertEqual(
            store.friendRequestInbox.requests.map(\.id), [pending.id],
            "Local database recovery retains the signed-in profile")
    }

    func testExplicitDirectionWinsAndMissingDirectionUsesRecipient() throws {
        let cases: [(String?, Int32, Int32)] = [
            ("incoming", 2, 2), ("outgoing", 1, 1), (nil, 1, 2), (nil, 2, 1),
        ]
        for (direction, currentUserID, peerUID) in cases {
            let context = FriendRequestProfileContext(
                request: try request(direction: direction), currentUserID: currentUserID)
            XCTAssertEqual(context.peerUID, peerUID)
        }
    }

    func testHistoryPrioritizesUnresolvedRequestsAndKeepsArchivingPrivate() throws {
        let oldServer = try request(id: "sent", status: "archived", direction: "outgoing")
        let received = try request(
            id: "received", status: "archived", createdAt: "2026-09-02T00:00:00Z")
        let history = try FriendRequest.history(
            [
                request(id: "resolved", status: "accepted", createdAt: "2026-09-04T00:00:00Z"),
                request(id: "inbox"), oldServer, received,
                request(id: "new", direction: "outgoing", createdAt: "2026-09-03T00:00:00Z"),
                request(id: "rejected", status: "rejected"),
            ], for: 1)
        XCTAssertEqual(history.map(\.id), ["new", "received", "sent", "resolved", "rejected"])
        XCTAssertEqual(oldServer.visibleStatus(for: 1), .pending)
        XCTAssertEqual(received.visibleStatus(for: 1), .archived)
        XCTAssertEqual(received.visibleStatus(for: 2), .pending)
    }

    func testEveryHistoricalStatusPreservesFullVerificationSnapshot() throws {
        let question = "Original question\nSecond line\n第三行"
        let message = "Full answer\n\nIncluding spacing and **literal markdown**"
        for status in ["pending", "archived", "accepted", "rejected"] {
            for direction in ["incoming", "outgoing"] {
                let context = FriendRequestProfileContext(
                    request: try request(
                        status: status, direction: direction, question: question, message: message),
                    currentUserID: 1)
                XCTAssertEqual(context.id, "request-one")
                XCTAssertEqual(context.question, question)
                XCTAssertEqual(context.message, message)
            }
        }
    }

    func testDifferentRequestsForSamePeerKeepDistinctRouteIdentityAndContent() throws {
        let first = FriendRequestProfileContext(
            request: try request(id: "first", question: "Old question", message: "Old answer"),
            currentUserID: 1)
        let second = FriendRequestProfileContext(
            request: try request(id: "second", question: "New question", message: "New answer"),
            currentUserID: 1)
        XCTAssertEqual(first.peerUID, second.peerUID)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(Set([first, second]).count, 2)
        XCTAssertEqual(first.question, "Old question")
        XCTAssertEqual(first.message, "Old answer")
    }

    func testAbsentAndEmptyMessagesRemainFaithfulToSelectedRequest() throws {
        for message in [nil, ""] as [String?] {
            let context = FriendRequestProfileContext(
                request: try request(question: nil, message: message), currentUserID: 1)
            XCTAssertNil(context.question)
            XCTAssertEqual(context.message, message)
        }
    }

    func testProfileContextIsAbsentForGenericWrongPeerAndChangedAccountOrSession() throws {
        let store = try store()
        defer { store.reset() }
        let context = FriendRequestProfileContext(request: try request(), currentUserID: 1)
        let generic = UserProfileView(uid: 2, currentUserID: 1, store: store, onOpenChat: { _ in })
        XCTAssertNil(generic.visibleRequestContext)
        let wrongPeer = UserProfileView(
            uid: 3, currentUserID: 1, store: store, requestContext: context, onOpenChat: { _ in })
        XCTAssertNil(wrongPeer.visibleRequestContext)
        let detail = UserProfileView(
            uid: 2, currentUserID: 1, store: store, requestContext: context, onOpenChat: { _ in })
        XCTAssertEqual(detail.visibleRequestContext, context)
        store.currentUserProfile = try profile(uid: 3)
        XCTAssertNil(detail.visibleRequestContext)
        store.currentUserProfile = try profile(uid: 1)
        store.reset()
        store.currentUserProfile = try profile(uid: 1)
        XCTAssertNil(
            detail.visibleRequestContext, "Reauthentication must not reveal an old request snapshot"
        )
    }

    func testOnlyCurrentIncomingRequestsAllowDecisions() throws {
        for status in ["pending", "archived", "accepted", "rejected"] {
            for direction in ["incoming", "outgoing"] {
                let selected = try request(status: status, direction: direction)
                let context = FriendRequestProfileContext(request: selected, currentUserID: 1)
                let unresolved = status == "pending" || status == "archived"
                let actionable = direction == "incoming" && unresolved
                XCTAssertEqual(context.needsDecision, actionable)
                XCTAssertEqual(context.stillActionable(in: [selected], for: 1), actionable)
                XCTAssertFalse(context.stillActionable(in: [selected], for: 3))
                XCTAssertFalse(context.stillActionable(in: [], for: 1))
                let replacement = try request(id: "replacement")
                let accepted = try request(status: "accepted")
                let rejected = try request(status: "rejected")
                XCTAssertFalse(
                    context.stillActionable(in: [replacement, accepted, rejected], for: 1))
            }
        }
    }

    private func request(
        id: String = "request-one", status: String = "pending", direction: String? = nil,
        question: String? = "Original question", message: String? = "Original answer",
        createdAt: String = "2026-09-01T00:00:00Z"
    ) throws -> FriendRequest {
        var object: [String: Any] = [
            "id": id, "from": ["uid": 2, "username": "Peer", "gender": 0],
            "to": ["uid": 1, "username": "Me", "gender": 0],
            "createdAt": createdAt, "status": status,
        ]
        object["direction"] = direction
        object["question"] = question
        object["message"] = message
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            FriendRequest.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func profile(uid: Int32) throws -> MeResponse {
        try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                "{\"uid\":\(uid),\"username\":\"Me\",\"gender\":2,\"stickerPackOrder\":[],\"permissions\":[]}"
                    .utf8))
    }

    private func store() throws -> ChatStore {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        store.currentUserProfile = try profile(uid: 1)
        return store
    }
}
