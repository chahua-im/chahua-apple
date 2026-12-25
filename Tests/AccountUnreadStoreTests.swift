import ChahuaAPI
import Foundation
import XCTest

@testable import chahua_apple

@MainActor
final class AccountUnreadStoreTests: XCTestCase {
    func testFirstPagePublishesAccountTotalsBeforeTouchedPagesAreRepaired() async throws {
        let first = ConversationRef(chatId: "1")
        let later = ConversationRef(chatId: "2")
        let provisional = expectation(description: "account-wide first-page totals")
        let pageStarted = expectation(description: "continuation page in flight")
        let complete = expectation(description: "repaired back snapshot")
        var page: CheckedContinuation<UnreadSnapshotResponse, Never>?
        var firstBadge: AccountUnreadStore.Badges?
        var finalBadge: AccountUnreadStore.Badges?
        var selected = [ConversationRef]()
        let store = AccountUnreadStore(
            snapshot: { after in
                if after == nil {
                    return .init(
                        sharedRevision: 1, personalRevision: 1, complete: false, nextAfter: first,
                        collections: [self.collection(messages: 11, conversations: 2)],
                        contributions: [self.state(first, unread: 4)])
                }
                XCTAssertEqual(after, first)
                return await withCheckedContinuation {
                    page = $0
                    pageStarted.fulfill()
                }
            },
            selection: { keys in
                selected.append(contentsOf: keys)
                return .init(
                    sharedRevision: 3, personalRevision: 1, states: [self.state(later, unread: 0)])
            },
            publishStates: { _ in },
            publishBadges: { badges in
                if badges.icon == 2, badges.back == nil, firstBadge == nil {
                    firstBadge = badges
                    provisional.fulfill()
                }
                if badges.icon == 1, badges.back != nil, finalBadge == nil {
                    finalBadge = badges
                    complete.fulfill()
                }
            })
        defer { store.reset() }
        store.begin()
        store.negotiate(active: true, canRepair: true)
        await fulfillment(of: [provisional, pageStarted], timeout: 2)
        let totals = try XCTUnwrap(firstBadge)
        XCTAssertEqual(ConversationTabBadges(summaries: totals.summaries)[.groups], 2)

        // A deletion of a chat beyond the page boundary must not be undone by
        // a continuation that started before it. Select only that key.
        store.delete(later, ids: [MessageID(67)])
        let continuation = try XCTUnwrap(page)
        continuation.resume(
            returning: .init(
                sharedRevision: 2, personalRevision: 1, complete: true,
                contributions: [state(later, unread: 7)]))
        await fulfillment(of: [complete], timeout: 2)
        XCTAssertEqual(selected, [later])
        XCTAssertEqual(finalBadge?.back?.chats.map(\.chatId), [first.chatId])
        XCTAssertEqual(store.value(later)?.unreadMessageCount, 0)
    }

    func testSelectionsCoalesceAndAnInFlightResultCannotUndoRevocation() async throws {
        let keys = (1...205).map { ConversationRef(chatId: String($0)) }
        let firstBatchStarted = expectation(description: "first bounded batch")
        let nextBatchesFinished = expectation(description: "all accessible results applied")
        var batches = [[ConversationRef]]()
        var firstBatch: CheckedContinuation<Void, Never>?
        var refused: ConversationRef?
        var restoredOldState = false
        let store = AccountUnreadStore(
            snapshot: { _ in
                .init(
                    sharedRevision: 1, personalRevision: 1, complete: true, collections: [],
                    contributions: [])
            },
            selection: { requested in
                batches.append(requested)
                if batches.count == 1 {
                    refused = requested.first
                    await withCheckedContinuation {
                        firstBatch = $0
                        firstBatchStarted.fulfill()
                    }
                }
                return .init(
                    sharedRevision: 1, personalRevision: 1,
                    states: requested.map { self.state($0, unread: 1) })
            },
            publishStates: { updates in
                if updates.contains(where: { $0.scope == refused && $0.state != nil }) {
                    restoredOldState = true
                }
            },
            publishBadges: { badges in
                if badges.back?.chats.count == keys.count - 1 { nextBatchesFinished.fulfill() }
            })
        defer { store.reset() }
        store.watch(keys + Array(keys.prefix(10)))
        store.begin()
        store.negotiate(active: true, canRepair: true)
        await fulfillment(of: [firstBatchStarted], timeout: 2)
        let revoked = try XCTUnwrap(refused)
        store.revoke(revoked.chatId)
        try XCTUnwrap(firstBatch).resume()
        await fulfillment(of: [nextBatchesFinished], timeout: 2)
        XCTAssertEqual(batches.map(\.count), [100, 100, 5])
        XCTAssertEqual(Set(batches.flatMap { $0 }), Set(keys))
        let revokedState = try await store.read(revoked, fresh: true)
        XCTAssertNil(revokedState)
        XCTAssertNil(store.value(revoked))
        XCTAssertFalse(restoredOldState)
    }

    func testAccountReplacementDiscardsLateSnapshotWithHigherRevisions() async throws {
        let scope = ConversationRef(chatId: "1")
        let firstStarted = expectation(description: "old account request started")
        let newPublished = expectation(description: "replacement account displayed")
        let firstReturned = expectation(description: "old account request returned")
        var held: CheckedContinuation<UnreadSnapshotResponse, Never>?
        var requests = 0
        let newValue = state(scope, unread: 2)
        let oldValue = state(scope, unread: 98)
        let store = AccountUnreadStore(
            snapshot: { _ in
                requests += 1
                if requests == 1 {
                    let page = await withCheckedContinuation {
                        held = $0
                        firstStarted.fulfill()
                    }
                    firstReturned.fulfill()
                    return page
                }
                return .init(
                    sharedRevision: 1, personalRevision: 1, complete: true, collections: [],
                    contributions: [newValue])
            },
            selection: { _ in throw APIError.unavailable },
            publishStates: { _ in },
            publishBadges: { badges in
                if badges.back?.chats.first?.unreadCount == 2 { newPublished.fulfill() }
            })
        defer { store.reset() }
        store.begin()
        store.negotiate(active: true, canRepair: true)
        await fulfillment(of: [firstStarted], timeout: 2)
        store.reset()
        store.begin()
        store.negotiate(active: true, canRepair: true)
        await fulfillment(of: [newPublished], timeout: 2)
        try XCTUnwrap(held).resume(
            returning: .init(
                sharedRevision: 99, personalRevision: 99, complete: true, collections: [],
                contributions: [oldValue]))
        await fulfillment(of: [firstReturned], timeout: 2)
        XCTAssertEqual(store.value(scope), newValue)
    }

    func testCaughtUpReadAndRewindPreserveLaterPublicationsAndIndependentReactions() async throws {
        let scope = ConversationRef(chatId: "1")
        let initial = state(scope, unread: 1, cursor: 7)
        let wait = expectation(description: "initial state")
        let store = AccountUnreadStore(
            snapshot: { _ in
                .init(
                    sharedRevision: 1, personalRevision: 1, complete: true, collections: [],
                    contributions: [initial])
            },
            selection: { _ in throw APIError.unavailable },
            publishStates: { updates in
                if updates.contains(where: { $0.state == initial }) { wait.fulfill() }
            }, publishBadges: { _ in })
        defer { store.reset() }
        store.begin()
        store.negotiate(active: true, canRepair: false)
        await fulfillment(of: [wait], timeout: 2)

        let later = try TimelineTestFixtures.message(id: 19, chatID: "1", senderID: 2, at: 19)
        store.message(later, appeared: true, replay: false, memberVisible: true, uid: 1)
        store.message(later, appeared: true, replay: false, memberVisible: true, uid: 1)
        let read = AdvanceReadResponse(
            lastReadMessageId: MessageID(11), caughtUp: true, personalRevision: 3)
        store.personal(.advanced(conversation: scope, progress: read))
        XCTAssertEqual(store.value(scope)?.lastReadMessageId, MessageID(11))
        XCTAssertEqual(store.value(scope)?.unreadMessageCount, 1)

        let boundary = Date(timeIntervalSince1970: 5)
        let recent = Date(timeIntervalSince1970: 6)
        store.personal(
            .reactionsRead(
                conversation: scope, reactionsReadAt: boundary, hasUnreadReaction: false,
                personalRevision: 8))
        store.notification(
            .init(
                actorUid: 2, chatId: "1", messageId: MessageID(1), notificationType: .reaction,
                reaction: .init(added: true, createdAt: boundary)))
        XCTAssertEqual(store.value(scope)?.hasUnreadReaction, false)
        store.notification(
            .init(
                actorUid: 2, chatId: "1", messageId: MessageID(1), notificationType: .reaction,
                reaction: .init(added: true, createdAt: recent)))
        store.personal(
            .markedUnread(state: state(scope, unread: 1, cursor: 3), personalRevision: 5))
        store.personal(.advanced(conversation: scope, progress: read))
        XCTAssertEqual(store.value(scope)?.lastReadMessageId, MessageID(3))
        XCTAssertEqual(store.value(scope)?.unreadMessageCount, 1)
        XCTAssertEqual(store.value(scope)?.reactionsReadAt, boundary)
        XCTAssertEqual(store.value(scope)?.hasUnreadReaction, true)
    }

    func testRecallDeductsKnownArrivalsOnceAndRepairsOnlyUncertainScopes() async throws {
        let live = ConversationRef(chatId: "1")
        let capped = ConversationRef(chatId: "2")
        let thread = ConversationRef(chatId: "1", threadId: MessageID(4))
        let initial = [
            state(live, unread: 0, cursor: 5), state(capped, unread: 1000),
            state(thread, unread: 3, cursor: 8),
        ]
        let ready = expectation(description: "Base states available")
        let repaired = expectation(description: "Uncertain scopes repaired together")
        var requests = [[ConversationRef]]()
        let store = AccountUnreadStore(
            snapshot: { _ in
                .init(
                    sharedRevision: 1, personalRevision: 1, complete: true, collections: [],
                    contributions: initial)
            },
            selection: { scopes in
                requests.append(scopes)
                repaired.fulfill()
                return .init(
                    sharedRevision: 2, personalRevision: 2,
                    states: [
                        self.state(capped, unread: 999), self.state(thread, unread: 3, cursor: 7),
                    ])
            },
            publishStates: { updates in
                if updates.contains(where: { $0.state == initial[1] }) { ready.fulfill() }
            }, publishBadges: { _ in })
        defer { store.reset() }
        store.begin()
        store.negotiate(active: true, canRepair: true)
        await fulfillment(of: [ready], timeout: 2)
        let message = try TimelineTestFixtures.message(
            id: 20, chatID: "1", senderID: 2, at: 20,
            fields: ["mentions": [["uid": 1, "gender": 0, "username": "Reader"]]])
        XCTAssertTrue(MessageMentions.notifies(1, in: message))
        store.message(
            message, appeared: true, replay: false, memberVisible: true, uid: 1,
            suppressAttention: true)
        XCTAssertEqual(store.value(live)?.unreadMessageCount, 1)
        XCTAssertEqual(store.value(live)?.hasUnreadMention, false)
        store.delete(live, ids: [message.id])
        store.delete(live, ids: [message.id])
        store.message(message, appeared: true, replay: false, memberVisible: true, uid: 1)
        XCTAssertEqual(store.value(live)?.unreadMessageCount, 0)
        XCTAssertTrue(store.isReady(live))
        store.delete(capped, ids: [MessageID(99)])
        store.delete(thread, ids: [MessageID(8)])
        XCTAssertEqual(store.value(capped)?.unreadMessageCount, 1000)
        await fulfillment(of: [repaired], timeout: 2)
        XCTAssertEqual(requests.map { Set($0) }, [Set([capped, thread])])
    }

    func testBadgesUseSeparateMainBackTabAndArchivePolicies() async throws {
        let count = expectation(description: "conversation badges")
        let messages = expectation(description: "message badges")
        let old = Date(timeIntervalSince1970: 1)
        let rows = [
            state(.init(chatId: "1"), unread: 5),
            state(.init(chatId: "2"), unread: 9, muted: true, mention: true, reaction: true),
            state(.init(chatId: "3"), unread: 0, muted: true, reaction: true),
            state(.init(chatId: "4"), unread: 8, archived: true, muted: true, mention: true),
            state(.init(chatId: "2", threadId: MessageID(20)), unread: 4, mention: true),
            state(.init(chatId: "5"), unread: 2, muted: true, mutedUntil: old, muteOverride: false),
        ]
        var active: AccountUnreadStore.Badges?
        var toggled: AccountUnreadStore.Badges?
        let store = AccountUnreadStore(
            snapshot: { _ in
                .init(
                    sharedRevision: 1, personalRevision: 1, complete: true, collections: [],
                    contributions: rows)
            },
            selection: { _ in throw APIError.unavailable },
            publishStates: { _ in },
            publishBadges: { badges in
                guard let back = badges.back else { return }
                if !back.showUnreadMessageCount, active == nil {
                    active = badges
                    count.fulfill()
                }
                if back.showUnreadMessageCount, toggled == nil {
                    toggled = badges
                    messages.fulfill()
                }
            })
        defer { store.reset() }
        store.applySettings(.init(showMembershipMessages: true))
        store.applyDefaults(.init(muteGroupChatsByDefault: true, muteDirectChatsByDefault: false))
        store.begin()
        store.negotiate(active: true, canRepair: true)
        await fulfillment(of: [count], timeout: 2)
        store.applySettings(.init(showMembershipMessages: true, showUnreadMessageCount: true))
        await fulfillment(of: [messages], timeout: 2)

        let first = try XCTUnwrap(active)
        let second = try XCTUnwrap(toggled)
        XCTAssertEqual(
            first.icon, 4,
            "Muted mention/reaction chats count once each; threads and archive never count")
        XCTAssertEqual(second.icon, 7)
        XCTAssertEqual(
            second.back?.chats.map(\.chatId), ["1", "5"], "Back never uses muted attention")
        let tabs = ConversationTabBadges(summaries: second.summaries, showUnreadMessageCount: true)
        XCTAssertEqual(tabs.label(for: .groups), "7")
        XCTAssertEqual(tabs.label(for: .messages), "@")
        XCTAssertEqual(
            tabs.accessibilityValue(for: .messages),
            AppLanguage.localized("Unread mentions and replies"))
        let archive = ConversationTabBadges(
            summaries: second.summaries, archived: true, showUnreadMessageCount: true)
        XCTAssertEqual(archive.archiveEntryLabel(for: .messages), "1")
    }

    private func state(
        _ scope: ConversationRef, unread: Int64, cursor: UInt64? = nil, archived: Bool = false,
        muted: Bool = false, mutedUntil: Date? = nil, muteOverride: Bool? = nil,
        mention: Bool = false, reaction: Bool = false
    ) -> UnreadState {
        .init(
            conversation: scope, category: scope.threadId == nil ? .group : .thread,
            archived: archived, muted: muted, mutedUntil: mutedUntil, muteOverride: muteOverride,
            subscribed: scope.threadId == nil ? nil : true,
            lastReadMessageId: cursor.map(MessageID.init),
            unreadMessageCount: unread, hasUnreadMention: mention, hasUnreadReaction: reaction)
    }

    private func collection(messages: Int64, conversations: Int64) -> UnreadCollection {
        .init(
            category: .group, archived: false, muted: false, unreadMessageCount: messages,
            unreadConversationCount: conversations, badgeConversationCount: conversations,
            hasUnreadMention: false, hasUnreadReaction: false)
    }
}
