import ChahuaAPI
import Combine
import Foundation
import XCTest

@testable import chahua_apple

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

@MainActor
final class ConversationScopeTests: XCTestCase {
    func testMentionLifecycleCallsShareRequestsAndLateSnapshotsKeepDismissals() async throws {
        let source = ScriptedTimelineSource(pages: [
            .success(
                try TimelineTestFixtures.page([
                    TimelineTestFixtures.message(id: 1, at: 1),
                    TimelineTestFixtures.message(id: 2, at: 2),
                ]))
        ])
        let held = expectation(description: "Mention snapshot held")
        var release: CheckedContinuation<Void, Never>?
        var requests = 0
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: source,
            messageStore: source.store,
            fetchUnreadMentions: { _ in
                requests += 1
                if requests == 1 {
                    await withCheckedContinuation {
                        release = $0
                        held.fulfill()
                    }
                }
                return .init(messageIds: [MessageID(2)])
            })
        await model.open()
        model.setReadTrackingActive(true)
        await fulfillment(of: [held], timeout: 2)
        for _ in 0..<3 { model.refreshUnreadActivity(changed: false) }
        model.setRealtimeStatus(.connected)
        release?.resume()
        await source.drain()
        XCTAssertEqual(requests, 1)
        await model.jumpToNextMention()
        XCTAssertEqual(model.unreadMentionJumpCount, 0)
        model.refreshUnreadActivity(mentions: true, reactions: false)
        await source.drain()
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(
            model.unreadMentionJumpCount, 0, "Late snapshots cannot restore visited IDs.")
        model.close()
    }

    func testReceiptInvalidationsFilterReadersAndCoalesceOnlyTheChangedScope() async throws {
        let source = ScriptedTimelineSource(pages: [])
        let held = expectation(description: "Thread receipt held")
        let rerun = expectation(description: "Thread receipt refreshed once")
        let parentRefreshed = expectation(description: "Parent receipt refreshed")
        var release: CheckedContinuation<MessageID?, Never>?
        var scopes: [String?] = []
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: false, source: source,
            messageStore: source.store, threadID: "10",
            fetchReadReceipt: { scope in
                scopes.append(scope)
                if scope == "10", scopes.filter({ $0 == "10" }).count == 1 {
                    return await withCheckedContinuation {
                        release = $0
                        held.fulfill()
                    }
                }
                if scope == "10" { rerun.fulfill() }
                if scope == nil, scopes.filter({ $0 == nil }).count == 2 {
                    parentRefreshed.fulfill()
                }
                return MessageID(12)
            })
        model.setReadTrackingActive(true)
        await fulfillment(of: [held], timeout: 2)
        model.refreshReadReceipt(changed: false)
        model.refreshReadReceipt(changed: false)
        model.readReceiptChanged(.init(chatId: "chat", readerUid: 1))
        model.readReceiptChanged(
            .init(chatId: "chat", readerUid: 2, threadRootId: MessageID(99)))
        for _ in 0..<3 {
            model.readReceiptChanged(
                .init(chatId: "chat", readerUid: 2, threadRootId: MessageID(10)))
        }
        release?.resume(returning: MessageID(11))
        await fulfillment(of: [rerun], timeout: 2)
        await source.drain()
        XCTAssertEqual(scopes.filter { $0 == "10" }.count, 2)
        XCTAssertEqual(scopes.filter { $0 == nil }.count, 1)
        model.readReceiptChanged(.init(chatId: "chat", readerUid: 2))
        await fulfillment(of: [parentRefreshed], timeout: 2)
        XCTAssertEqual(scopes.filter { $0 == "10" }.count, 2)
        XCTAssertEqual(scopes.filter { $0 == nil }.count, 2)
        model.close()
    }

    func testHealthyForegroundKeepsReceiptsMessagesAndActivityUntilReconnect() async throws {
        let initial = try TimelineTestFixtures.page([
            TimelineTestFixtures.message(id: 1, at: 1)
        ])
        let source = ScriptedTimelineSource(pages: [.success(initial), .success(initial)])
        var receiptRequests = 0
        var reactionRequests = 0
        let ready = expectation(description: "Read receipt and reaction activity installed")
        let reconnectedReceipt = expectation(description: "Receipt refreshed after reconnect")
        let reconnectedReactions = expectation(description: "Reactions refreshed after reconnect")
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: false, source: source,
            messageStore: source.store,
            fetchReadReceipt: { _ in
                receiptRequests += 1
                if receiptRequests == 2 { reconnectedReceipt.fulfill() }
                return MessageID(1)
            },
            fetchUnreadReactions: { _, _ in
                reactionRequests += 1
                if reactionRequests == 2 { reconnectedReactions.fulfill() }
                return .init(messageIds: [MessageID(1)], readThrough: "snapshot")
            })
        let readiness = model.$rows.combineLatest(model.$unreadReactionJumpCount)
            .first { rows, reactions in
                reactions == 1
                    && rows.contains {
                        if case .message(let row) = $0 { return row.isRead }
                        return false
                    }
            }
            .sink { _ in ready.fulfill() }
        defer { readiness.cancel() }
        await model.open()
        model.setRealtimeStatus(.connected)
        model.setReadTrackingActive(true)
        await fulfillment(of: [ready], timeout: 2)
        model.setReadTrackingActive(false)
        source.store.apply(.message(try TimelineTestFixtures.message(id: 2, at: 2)))
        model.setReadTrackingActive(true)
        await source.drain()
        XCTAssertEqual(receiptRequests, 1)
        XCTAssertEqual(reactionRequests, 1)
        XCTAssertEqual(source.queries.count, 1)
        XCTAssertEqual(model.rows.compactMap(\.messageID), [MessageID(1), MessageID(2)])
        XCTAssertEqual(model.unreadReactionJumpCount, 1)
        XCTAssertTrue(
            model.rows.contains {
                if case .message(let row) = $0 { return row.isRead }
                return false
            })
        model.setRealtimeStatus(.reconnecting)
        model.setRealtimeStatus(.connected)
        await model.reconcileAfterReconnect()
        await fulfillment(of: [reconnectedReceipt, reconnectedReactions], timeout: 2)
        XCTAssertEqual(receiptRequests, 2)
        XCTAssertEqual(reactionRequests, 2)
        XCTAssertEqual(source.queries.count, 2)
        XCTAssertEqual(model.unreadReactionJumpCount, 1)
        model.close()
    }

    func testKnownZeroActivityIsReusableButBackgroundChangesCannotBeLost() async throws {
        let source = ScriptedTimelineSource(pages: [])
        var mentions = 0
        var reactions = 0
        let model = ConversationTimelineModel(
            chatID: "chat", currentUserID: 1, isGroupChat: true, source: source,
            messageStore: source.store,
            fetchUnreadMentions: { _ in
                mentions += 1
                return .init(messageIds: [MessageID(2)])
            },
            fetchUnreadReactions: { _, _ in
                reactions += 1
                return .init(messageIds: [MessageID(3)], readThrough: "snapshot")
            })
        model.updateUnreadActivityState(unreadMentions: 0, unreadReactions: 0)
        model.setReadTrackingActive(true)
        await source.drain()
        XCTAssertEqual(mentions, 0)
        XCTAssertEqual(reactions, 0)
        model.setReadTrackingActive(false)
        model.refreshUnreadActivity()
        model.updateUnreadActivityState(unreadMentions: 0, unreadReactions: 0)
        model.setReadTrackingActive(true)
        await source.drain()
        XCTAssertEqual(mentions, 1)
        XCTAssertEqual(reactions, 1)
        XCTAssertEqual(model.unreadMentionJumpCount, 1)
        XCTAssertEqual(model.unreadReactionJumpCount, 1)
        model.setReadTrackingActive(false)
        model.setReadTrackingActive(true)
        await source.drain()
        XCTAssertEqual(mentions, 1)
        XCTAssertEqual(reactions, 1)
        model.close()
    }

    func testAbsoluteMembershipUpdatesVisibleThreadWithoutInvalidatingOrdinaryReplies()
        async throws
    {
        let api = FakeChatAPI()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let model = ThreadSubscriptionModel(chatID: "chat", threadID: "10", store: store)
        var invalidations: [ConversationKey] = []
        let observation = store.threadSubscriptionInvalidations.sink { invalidations.append($0) }
        defer { observation.cancel() }
        let absolute = ThreadSubscriptionStatus(subscribed: false, archived: true)
        await store.applyRealtimeEvent(
            .threadMembershipChanged(
                .init(threadRootId: "10", chatId: "chat", status: absolute)), currentUserID: 1)
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(model.status, absolute)
        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.loadFailed, "An older failed HTTP read cannot replace a snapshot.")
        await store.applyRealtimeEvent(
            .threadUpdate(
                .init(
                    threadRootId: "10", chatId: "chat", lastReplyAt: Date(), replyCount: 2)),
            currentUserID: 1)
        XCTAssertTrue(invalidations.isEmpty)
        XCTAssertEqual(model.status, absolute)
    }

    func testManualRefreshOwnsProgressDuringLoadingAndConnectionRecovery() {
        for connection in [
            RealtimeConnectionStatus.idle, .connecting, .connected, .reconnecting, .unavailable,
        ] {
            var state = ChatState()
            state.realtimeStatus = connection
            state.chatListLoadPhase = .loading
            state.threadListLoadPhase = .loading
            state.savedListPagePhases[.activeChats] = .loading
            var status = ConversationListLoadStatus(state: state, scope: .messages)
            switch connection {
            case .idle, .connected: XCTAssertEqual(status.activity(loadingRequests: true), .initial)
            case .connecting: XCTAssertEqual(status.activity(loadingRequests: true), .connecting)
            case .reconnecting:
                XCTAssertEqual(status.activity(loadingRequests: true), .reconnecting)
            case .unavailable: XCTAssertEqual(status.activity(loadingRequests: true), .unavailable)
            }
            for source in [ConversationListRefresh.nativePull, .manual] {
                status.refresh = source
                XCTAssertEqual(status.activity(loadingRequests: true), .manual)
                XCTAssertFalse(status.showsRetry)
                status.isActive = false
                XCTAssertNil(status.activity(loadingRequests: true))
                status.isActive = true
            }
        }
    }

    func testListActivityFollowsVisibleRequestsAndPagesNotPendingCursors() {
        var state = ChatState()
        state.chatListLoadPhase = .loaded
        state.threadListLoadPhase = .loaded
        state.archivedChatListLoadPhase = .loaded
        state.archivedThreadListLoadPhase = .loaded
        state.savedListHasMore = [.activeChats, .archivedThreads]
        func activity(
            _ scope: ConversationListScope, archived: Bool = false, requests: Bool = false
        )
            -> ConversationListLoadStatus.Activity?
        {
            ConversationListLoadStatus(state: state, scope: scope, archivedMode: archived)
                .activity(loadingRequests: requests)
        }
        XCTAssertNil(activity(.messages))
        XCTAssertEqual(activity(.messages, requests: true), .requests)
        XCTAssertEqual(activity(.dms, requests: true), .requests)
        XCTAssertNil(activity(.groups, requests: true))
        XCTAssertNil(activity(.threads, requests: true))
        XCTAssertNil(activity(.messages, archived: true, requests: true))
        state.savedListPagePhases[.archivedThreads] = .loading
        XCTAssertNil(activity(.messages))
        XCTAssertNil(activity(.groups, archived: true))
        XCTAssertEqual(activity(.messages, archived: true), .page)
        state.savedListPagePhases[.activeChats] = .loading
        XCTAssertEqual(activity(.dms), .page)
        XCTAssertEqual(activity(.dms, requests: true), .requests)
        state.savedListPagePhases[.activeChats] = .failed
        XCTAssertNil(activity(.dms))
        state.chatListLoadPhase = .loading
        state.listAvailability[.activeChats] = .cached(complete: true)
        XCTAssertEqual(activity(.messages, requests: true), .refreshing)
        var offline = ConversationListLoadStatus(
            state: state, scope: .messages, canFetchHistory: false)
        XCTAssertNil(offline.activity(loadingRequests: true))
        XCTAssertTrue(offline.showsRetry)
        offline.isActive = false
        XCTAssertFalse(offline.showsRetry)
    }

    #if os(iOS)
        func testPullProgressReversesAndStaysWithinTheRevealedGap() {
            XCTAssertEqual(ConversationListPull.progress(offset: 80), 0)
            XCTAssertEqual(ConversationListPull.progress(offset: -24), 0)
            let partial = ConversationListPull.progress(offset: -84)
            XCTAssertGreaterThan(partial, 0)
            XCTAssertLessThan(partial, 1)
            XCTAssertEqual(ConversationListPull.progress(offset: -180), 1)
            XCTAssertLessThan(ConversationListPull.progress(offset: -72), partial)
            XCTAssertEqual(ConversationListPull.progress(offset: 0), 0)
        }
    #endif

    func testScopesOverlapWithoutConfusingThreadsWithTheirParentAndRespectDraftActivity() throws {
        let group = ChatListItem(
            id: "group", name: "Group", lastMessageAt: Date(timeIntervalSince1970: 20),
            unreadCount: 0, archived: false, kind: .group)
        let dm = ChatListItem(
            id: "dm", name: "DM", lastMessageAt: Date(timeIntervalSince1970: 30), unreadCount: 0,
            archived: false, kind: .dm)
        let archived = ChatListItem(id: "archived", unreadCount: 0, archived: true, kind: .group)
        let archivedDM = ChatListItem(
            id: "archived-dm", lastMessageAt: Date(timeIntervalSince1970: 45), unreadCount: 1,
            archived: true, kind: .dm)
        let thread = try ScopeTestFixtures.thread(chatID: "group", id: 1, at: 40)
        let archivedThread = try ScopeTestFixtures.thread(
            chatID: "group", id: 2, at: 50, archived: true)
        let chats = [group, archived, dm, archivedDM]
        let threads = [archivedThread, thread]
        let parentKey = ConversationKey(chatID: "group")
        let threadKey = ConversationKey(chatID: "group", threadID: "1")
        XCTAssertEqual(
            ConversationListItem.entries(chats: chats, threads: threads, scope: .messages).map(
                \.id), [threadKey, .init(chatID: "dm"), parentKey])
        XCTAssertEqual(
            ConversationListItem.entries(
                chats: chats, threads: threads, scope: .messages, showThreadsInMessages: false
            ).map(\.id), [.init(chatID: "dm"), parentKey])
        XCTAssertEqual(
            ConversationListItem.entries(chats: chats, threads: threads, scope: .groups).map(\.id),
            [parentKey])
        XCTAssertEqual(
            ConversationListItem.entries(chats: chats, threads: threads, scope: .dms).map(\.id),
            [.init(chatID: "dm")])
        XCTAssertEqual(
            ConversationListItem.entries(chats: chats, threads: threads, scope: .threads).map(\.id),
            [threadKey])
        XCTAssertEqual(
            ConversationListItem.entries(
                chats: chats, threads: threads, scope: .threads, showThreadsInMessages: false
            ).map(\.id), [threadKey])
        let reordered = ConversationListItem.entries(
            chats: chats, threads: threads, scope: .messages,
            draftUpdatedAt: [parentKey: Date(timeIntervalSince1970: 60)])
        XCTAssertEqual(reordered.map(\.id), [parentKey, threadKey, .init(chatID: "dm")])
        XCTAssertEqual(
            ConversationListItem.entries(
                chats: chats, threads: threads, scope: .messages, archived: true
            ).map(\.id),
            [
                .init(chatID: "group", threadID: "2"), .init(chatID: "archived-dm"),
                .init(chatID: "archived"),
            ])
        XCTAssertEqual(
            ConversationListItem.entries(
                chats: chats, threads: threads, scope: .messages, archived: true,
                showThreadsInMessages: false
            ).map(\.id), [.init(chatID: "archived-dm"), .init(chatID: "archived")])
        XCTAssertEqual(
            ConversationListItem.entries(
                chats: chats, threads: threads, scope: .groups, archived: true
            ).map(\.id),
            [.init(chatID: "archived")])
        XCTAssertEqual(
            ConversationListItem.entries(
                chats: chats, threads: threads, scope: .dms, archived: true
            ).map(\.id),
            [.init(chatID: "archived-dm")])
    }

    func testSwipeLabelsFollowSelectedLanguageAcrossChanges() {
        let cache = ConversationListSwipeActionCache()
        let chat = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        let english = cache.actions(language: .english, locale: Locale(identifier: "en_US"))
        let chinese = cache.actions(
            language: .simplifiedChinese, locale: Locale(identifier: "zh_Hans"))
        XCTAssertNotEqual(
            english.trailing(for: chat, archived: false).first?.title,
            chinese.trailing(for: chat, archived: false).first?.title)
        let restored = cache.actions(language: .english, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(
            restored.trailing(for: chat, archived: false).first?.title,
            english.trailing(for: chat, archived: false).first?.title)
    }

    func testSwipeActionsKeepUnreadThreadAndArchiveEligibilityLive() throws {
        let cache = ConversationListSwipeActionCache()
        let actions = cache.actions(language: .english, locale: Locale(identifier: "en"))
        let root = try ScopeTestFixtures.thread(id: 1).threadRootMessage
        let empty = ConversationListItem.chat(
            .init(id: "chat", unreadCount: 0, archived: false, kind: .group))
        XCTAssertNil(actions.leading(for: empty))
        for unreadCount in [Int64(0), 3] {
            let chat = ConversationListItem.chat(
                .init(
                    id: "chat", unreadCount: unreadCount, lastMessage: root,
                    archived: false, kind: .group))
            XCTAssertEqual(
                actions.leading(for: chat)?.action,
                (unreadCount > 0 ? ConversationListAction.markRead : .markUnread).rawValue)
            XCTAssertEqual(
                actions.trailing(for: chat, archived: false).map(\.action),
                [
                    ConversationListAction.archive.rawValue,
                    ConversationListAction.notificationSettings.rawValue,
                ])
            XCTAssertEqual(
                actions.trailing(for: chat, archived: true).first?.action,
                ConversationListAction.unarchive.rawValue)
            let thread = ConversationListItem.thread(
                .init(
                    chatId: "chat", chatName: "Parent", threadRootMessage: root,
                    lastReply: root, replyCount: 1,
                    lastReplyAt: Date(timeIntervalSince1970: 40), unreadCount: unreadCount,
                    subscribedAt: .distantPast, archived: false))
            XCTAssertEqual(
                actions.leading(for: thread)?.action,
                unreadCount > 0 ? ConversationListAction.markRead.rawValue : nil)
            XCTAssertEqual(
                actions.trailing(for: thread, archived: false).map(\.action),
                [
                    ConversationListAction.archive.rawValue,
                    ConversationListAction.muteThread.rawValue,
                ])
            XCTAssertEqual(
                actions.trailing(for: thread, archived: true).map(\.action),
                [ConversationListAction.unarchive.rawValue])
        }
    }

    func testRowEqualitySnapshotsDefaultsAndSenderWithoutIgnoringVisualChanges() async throws {
        let api = FakeChatAPI()
        await api.suspendNotificationPreferences()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        defer { store.reset() }
        let chat = ChatListItem(
            id: "chat", name: "Original", unreadCount: 0, archived: false, kind: .group)
        func row(draft: String = "", selected: Bool = false) -> ConversationListRow {
            ConversationListRow(
                item: .chat(chat), draft: draft, store: store,
                currentUserID: 1, isSelected: selected)
        }
        let original = row()
        XCTAssertEqual(original, row())
        XCTAssertNotEqual(original, row(draft: "Draft"))
        XCTAssertNotEqual(original, row(selected: true))
        let localization = ConversationListSwipeActionCache()
            .actions(language: .english, locale: Locale(identifier: "en"))
        XCTAssertNotEqual(
            original,
            ConversationListRow(
                item: .chat(chat), draft: "", store: store, currentUserID: 1, isSelected: false,
                localization: localization))
        XCTAssertNotEqual(
            original,
            ConversationListRow(
                item: .chat(chat), draft: "", store: store, currentUserID: 1,
                isSelected: false, badgeColor: .pink))
        let changed = ChatListItem(
            id: "chat", name: "Renamed", unreadCount: 2, mutedUntil: .distantFuture,
            archived: true, kind: .group)
        XCTAssertNotEqual(
            original,
            ConversationListRow(
                item: .chat(changed), draft: "", store: store,
                currentUserID: 1, isSelected: false))
        let restricted = chat.withMembershipMessagePolicy(
            .init(visibility: .nobody, canView: false))
        XCTAssertNotEqual(
            original,
            ConversationListRow(
                item: .chat(restricted), draft: "", store: store,
                currentUserID: 1, isSelected: false))
        let loading = Task { try await store.loadNotificationDefaults() }
        await api.waitForNotificationPreferenceRequest(saving: false)
        await api.resumeNotificationPreferenceRequest(
            saving: false,
            response: .init(muteGroupChatsByDefault: true, muteDirectChatsByDefault: false))
        try await loading.value
        let muted = row()
        XCTAssertNotEqual(original, muted, "Same store identity cannot hide changed mute defaults.")
        XCTAssertEqual(muted, row())
        store.currentUserProfile = try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                #"{"uid":1,"username":"Ada","gender":2,"stickerPackOrder":[],"permissions":[]}"#
                    .utf8))
        XCTAssertNotEqual(muted, row(), "A pending preview must see the current sender name.")
    }

    func testListSnapshotRefreshesPayloadsWithStableConversationIDs() throws {
        let cache = ConversationListSnapshotCache()
        let original = ChatListItem(
            id: "group", name: "Original", lastMessageAt: Date(timeIntervalSince1970: 20),
            unreadCount: 0, archived: false, kind: .group)
        let updated = ChatListItem(
            id: "group", name: "Renamed", lastMessageAt: Date(timeIntervalSince1970: 20),
            unreadCount: 3, mutedUntil: .distantFuture, archived: false, kind: .group)
        let thread = try ScopeTestFixtures.thread(chatID: "group", id: 1, unreadCount: 0)
        let updatedThread = try ScopeTestFixtures.thread(chatID: "group", id: 1, unreadCount: 2)
        let before = cache.snapshot(chats: [original], threads: [thread], scope: .messages)
        let after = cache.snapshot(chats: [updated], threads: [updatedThread], scope: .messages)
        XCTAssertEqual(before.items.map(\.id), after.items.map(\.id))
        XCTAssertEqual(after.items, [.thread(updatedThread), .chat(updated)])
        XCTAssertEqual(after.items.map(\.unreadCount), [2, 3])
        XCTAssertEqual(after.items.last?.title, "Renamed")
        XCTAssertEqual(after.conversationRefs, before.conversationRefs)
        XCTAssertEqual(
            after.conversationRefs,
            [
                ConversationRef(chatId: "group", threadId: MessageID(1)),
                ConversationRef(chatId: "group"),
            ])
    }

    func testListSnapshotTracksDraftRemovalMembershipAndScopeChanges() throws {
        let cache = ConversationListSnapshotCache()
        let group = ChatListItem(
            id: "group", lastMessageAt: Date(timeIntervalSince1970: 20),
            unreadCount: 0, archived: false, kind: .group)
        let dm = ChatListItem(
            id: "dm", lastMessageAt: Date(timeIntervalSince1970: 30),
            unreadCount: 0, archived: false, kind: .dm)
        let archived = ChatListItem(id: "archived", unreadCount: 0, archived: true, kind: .group)
        let thread = try ScopeTestFixtures.thread(chatID: "group", id: 1)
        let parentKey = group.id
        let drafted = cache.snapshot(
            chats: [group, dm], threads: [thread], scope: .messages,
            draftUpdatedAt: [.init(chatID: parentKey): Date(timeIntervalSince1970: 60)])
        XCTAssertEqual(drafted.items.first?.id, .init(chatID: parentKey))
        let cleared = cache.snapshot(chats: [group, dm], threads: [thread], scope: .messages)
        XCTAssertEqual(cleared.items, [.thread(thread), .chat(dm), .chat(group)])
        let withoutThreads = cache.snapshot(
            chats: [group, dm], threads: [thread], scope: .messages, showThreadsInMessages: false)
        XCTAssertEqual(withoutThreads.items, [.chat(dm), .chat(group)])
        XCTAssertEqual(withoutThreads.conversationRefs.count, 2)
        XCTAssertEqual(
            cache.snapshot(chats: [group, dm], threads: [thread], scope: .groups).items,
            [.chat(group)])
        XCTAssertEqual(
            cache.snapshot(
                chats: [group, dm, archived], threads: [thread], scope: .messages, archived: true
            ).items,
            [.chat(archived)])
        let paged = cache.snapshot(chats: [group], threads: [thread], scope: .messages)
        XCTAssertEqual(paged.items, [.thread(thread), .chat(group)])
        XCTAssertEqual(paged.conversationRefs.count, 2)
    }

    func testListActivityTiesKeepChatAndLexicalThreadOrderingWithOlderDrafts() throws {
        let group = ChatListItem(
            id: "group", lastMessageAt: Date(timeIntervalSince1970: 40),
            unreadCount: 0, archived: false, kind: .group)
        let first = try ScopeTestFixtures.thread(chatID: "group", id: 10)
        let second = try ScopeTestFixtures.thread(chatID: "group", id: 2)
        let entries = ConversationListItem.entries(
            chats: [group], threads: [second, first], scope: .messages,
            draftUpdatedAt: [.init(chatID: "group"): Date(timeIntervalSince1970: 1)])
        XCTAssertEqual(entries, [.chat(group), .thread(first), .thread(second)])
    }

    func testScopeDragSelectsTheSegmentUnderThePointerRatherThanTheClosestCenter() throws {
        let all = CGRect(x: 3, y: 0, width: 40, height: 44)
        let groups = CGRect(x: 43, y: 0, width: 80, height: 44)
        let track = ConversationScopeDragTrack(frames: [.messages: all, .groups: groups])
        let start = CGPoint(x: 23, y: 22)
        let x = try XCTUnwrap(track.dragX(from: start, to: CGPoint(x: 45, y: 22)))
        XCTAssertEqual(track.destination(at: x), .groups)
        let lens = try XCTUnwrap(track.lensFrame(at: x))
        XCTAssertEqual(lens.midX, 45, accuracy: 0.01)
        XCTAssertGreaterThan(lens.width, all.width)
        XCTAssertLessThan(lens.width, groups.width)
    }

    func testScopeDragClampsToThePhysicalEndAndRejectsVerticalExit() {
        let groups = CGRect(x: 3, y: 0, width: 80, height: 44)
        let all = CGRect(x: 83, y: 0, width: 40, height: 44)
        let track = ConversationScopeDragTrack(frames: [.messages: all, .groups: groups])
        let start = CGPoint(x: 100, y: 22)
        XCTAssertNil(track.dragX(from: start, to: CGPoint(x: 106, y: 40)))
        XCTAssertNil(track.dragX(from: start, to: CGPoint(x: 5, y: 58)))
        XCTAssertEqual(track.destination(at: -10), .groups)
        XCTAssertEqual(track.lensFrame(at: -10), groups)
        XCTAssertEqual(track.destination(at: 135), .messages)
        XCTAssertEqual(track.lensFrame(at: 135), all)
    }

    func testAuthoritativeBadgesPrioritizeUnmutedAttentionAndKeepArchiveSeparate() {
        let summaries = [
            ConversationUnreadSummary(
                key: "groups", unreadAttentionCount: 5, unreadConversationCount: 80,
                unreadMessageCount: 99, unreadUnmutedAttentionCount: 0,
                unreadUnmutedConversationCount: 30, unreadUnmutedMessageCount: 40),
            ConversationUnreadSummary(
                key: "messages-with-threads", unreadAttentionCount: 5,
                unreadConversationCount: 90, unreadMessageCount: 100,
                unreadUnmutedAttentionCount: 2, unreadUnmutedConversationCount: 40,
                unreadUnmutedMessageCount: 50),
            ConversationUnreadSummary(
                key: "messages-with-threads-archived", unreadAttentionCount: 1,
                unreadConversationCount: 8, unreadMessageCount: 12,
                unreadUnmutedAttentionCount: 0, unreadUnmutedConversationCount: 0,
                unreadUnmutedMessageCount: 0),
        ]
        let active = ConversationTabBadges(summaries: summaries)
        XCTAssertEqual(active[.groups], 30)
        XCTAssertEqual(active.label(for: .groups), "30", "Muted mentions must not win.")
        XCTAssertEqual(active[.messages], 40)
        XCTAssertEqual(active.label(for: .messages), "@")
        XCTAssertNil(active.label(for: .dms), "Never derive missing summaries from loaded pages.")
        let archived = ConversationTabBadges(summaries: summaries, archived: true)
        XCTAssertEqual(archived[.messages], 8)
        XCTAssertEqual(archived.label(for: .messages), "@")
        XCTAssertEqual(archived.archiveEntryLabel(for: .messages), "8")
        let messageCounts = ConversationTabBadges(
            summaries: summaries, showUnreadMessageCount: true)
        XCTAssertEqual(messageCounts[.groups], 40)
        XCTAssertEqual(messageCounts.label(for: .groups), "40")
        XCTAssertEqual(messageCounts[.messages], 50)
        XCTAssertEqual(messageCounts.label(for: .messages), "@")
        let archivedMessageCounts = ConversationTabBadges(
            summaries: summaries, archived: true, showUnreadMessageCount: true)
        XCTAssertEqual(archivedMessageCounts.archiveEntryLabel(for: .messages), "8")
        XCTAssertEqual(archivedMessageCounts.label(for: .messages), "@")
    }

    func testArchiveEntryNeverUsesAttentionOrMessageModeAndTabNumbersCapForDisplay() {
        let summaries = [
            ConversationUnreadSummary(
                key: "groups", unreadAttentionCount: 0, unreadConversationCount: 1,
                unreadMessageCount: 1000, unreadUnmutedAttentionCount: 0,
                unreadUnmutedConversationCount: 1, unreadUnmutedMessageCount: 1000),
            ConversationUnreadSummary(
                key: "groups-archived", unreadAttentionCount: 9, unreadConversationCount: 0,
                unreadMessageCount: 0, unreadUnmutedAttentionCount: 0,
                unreadUnmutedConversationCount: 0, unreadUnmutedMessageCount: 0),
        ]
        for showMessages in [false, true] {
            let active = ConversationTabBadges(
                summaries: summaries, showUnreadMessageCount: showMessages)
            XCTAssertEqual(active.label(for: .groups), showMessages ? "999+" : "1")
            let archived = ConversationTabBadges(
                summaries: summaries, archived: true, showUnreadMessageCount: showMessages)
            XCTAssertEqual(archived.label(for: .groups), "@")
            XCTAssertNil(archived.archiveEntryLabel(for: .groups))
            XCTAssertEqual(archived.archiveEntryAccessibilityValue(for: .groups), "")
        }
    }

    func testMessagePreferenceSelectsItsOwnServerSummaryAndAllViewsAreRequested() {
        let summaries = [
            ConversationUnreadSummary(
                key: "messages", unreadAttentionCount: 0, unreadConversationCount: 3,
                unreadMessageCount: 4, unreadUnmutedAttentionCount: 0,
                unreadUnmutedConversationCount: 2, unreadUnmutedMessageCount: 3),
            ConversationUnreadSummary(
                key: "threads", unreadAttentionCount: 0, unreadConversationCount: 7,
                unreadMessageCount: 9, unreadUnmutedAttentionCount: 0,
                unreadUnmutedConversationCount: 6, unreadUnmutedMessageCount: 8),
        ]
        let badges = ConversationTabBadges(summaries: summaries, showThreadsInMessages: false)
        XCTAssertEqual(badges[.messages], 2)
        XCTAssertEqual(badges[.threads], 6)
        XCTAssertEqual(Set(ConversationTabBadges.unreadViews.map(\.key)).count, 10)
        XCTAssertEqual(ConversationTabBadges(summaries: summaries)[.messages], 0)
        let messageCounts = ConversationTabBadges(
            summaries: summaries, showThreadsInMessages: false, showUnreadMessageCount: true)
        XCTAssertEqual(messageCounts[.messages], 3)
        XCTAssertEqual(messageCounts[.threads], 8)
    }

    func testNotificationOverrideDefaultsAndTemporaryExpiryMatrix() {
        let expiry = Date(timeIntervalSince1970: 100)
        for kind in [ChatKind.group, .dm] {
            for defaultMuted in [false, true] {
                let defaults = NotificationSettingsResponse(
                    muteGroupChatsByDefault: defaultMuted, muteDirectChatsByDefault: defaultMuted)
                for override in [nil, false, true] as [Bool?] {
                    let chat = ChatListItem(
                        id: "chat", unreadCount: 7, mutedUntil: expiry,
                        muteOverride: override, isMuted: true, archived: false, kind: kind)
                    let permanent = override ?? defaultMuted
                    XCTAssertEqual(chat.notificationPermanentlyMuted(defaults: defaults), permanent)
                    XCTAssertTrue(
                        chat.notificationMuted(
                            defaults: defaults, now: expiry.addingTimeInterval(-1)))
                    XCTAssertEqual(
                        chat.notificationMuted(defaults: defaults, now: expiry), permanent)
                    XCTAssertEqual(
                        chat.notificationMuted(
                            defaults: defaults, now: expiry.addingTimeInterval(1)), permanent)
                    XCTAssertEqual(chat.unreadCount, 7)
                    XCTAssertEqual(
                        ConversationListItem.chat(chat).hasMutedBadges(
                            defaults: defaults, now: expiry), permanent)
                }
            }
        }
    }

    func testRowAttentionUsesWireKindAndMutedBadgesRespectTimeBoundary() throws {
        let now = Date(timeIntervalSince1970: 100)
        for kind in [ChatKind.group, .dm] {
            let chat = ConversationListItem.chat(
                ChatListItem(
                    id: "chat", unreadCount: 0, unreadMentions: 2, unreadReactions: 3,
                    mutedUntil: now, archived: false, kind: kind))
            XCTAssertEqual(chat.unreadMentions, kind == .group ? 2 : 0)
            XCTAssertEqual(chat.unreadReactions, 3)
            XCTAssertFalse(chat.hasMutedBadges(now: now))
            XCTAssertTrue(chat.hasMutedBadges(now: now.addingTimeInterval(-1)))
            let archived = ConversationListItem.chat(
                ChatListItem(
                    id: "archived", unreadCount: 0, unreadMentions: 1,
                    unreadReactions: 1, archived: true, kind: kind))
            XCTAssertTrue(archived.hasMutedBadges(now: now))

            let root = try TimelineTestFixtures.message(id: 1, at: 1).replyPreview
            let thread = ConversationListItem.thread(
                ThreadListItem(
                    chatId: "unloaded-parent", chatName: "", threadRootMessage: root,
                    replyCount: 0, lastReplyAt: now,
                    unreadCount: 0, unreadMentions: 2, unreadReactions: 3,
                    chatKind: kind, subscribedAt: now, archived: true))
            XCTAssertEqual(thread.unreadMentions, kind == .group ? 2 : 0)
            XCTAssertEqual(thread.unreadReactions, 3)
            XCTAssertTrue(thread.hasMutedBadges(now: now))
        }
    }

    func testPendingThreadRepliesStayInTheirTimelineThroughAcknowledgement() async throws {
        let store = ConversationMessageStore()
        for (id, threadID) in [("parent", nil), ("one", "one"), ("two", "two")]
            as [(String, String?)]
        {
            store.replacePending(
                chatID: "chat", threadID: threadID,
                with: [
                    PendingOutgoingMessage(
                        chatID: "chat", threadID: threadID, clientGeneratedID: id,
                        body: .init(messageType: .text, clientGeneratedId: id, message: id),
                        enqueuedAt: Date(), senderID: 1, phase: .queued(blockedBy: nil))
                ])
        }
        XCTAssertEqual(store.pending(chatID: "chat").map(\.clientGeneratedID), ["parent"])
        XCTAssertEqual(
            store.pending(chatID: "chat", threadID: "one").map(\.clientGeneratedID), ["one"])
        let acknowledged = try TimelineTestFixtures.message(
            id: 1, at: 1, clientGeneratedID: "one", fields: ["replyRootId": "one"])
        store.replacePending(chatID: "chat", threadID: "one", with: [], acknowledging: acknowledged)
        XCTAssertTrue(store.pending(chatID: "chat", threadID: "one").isEmpty)
        XCTAssertEqual(
            store.pending(chatID: "chat", threadID: "two").map(\.clientGeneratedID), ["two"])
        XCTAssertEqual(store.pending(chatID: "chat").map(\.clientGeneratedID), ["parent"])
    }
    func testMessagePreviewsExpandMentionsInSharedRenderer() throws {
        let message = try TimelineTestFixtures.message(
            id: 1, at: 1,
            text: "Hi 👋 @[uid:2], @[uid:9], @[uid:2], @[uid:nope]",
            fields: [
                "mentions": [
                    ["uid": 2, "gender": 0, "username": "Grace"],
                    ["uid": 2, "gender": 0, "username": "Ada"],
                    ["uid": 2, "gender": 0, "username": ""],
                ]
            ])
        let preview = message.replyPreview
        let group = ConversationListItem.chat(
            ChatListItem(
                id: "group", name: "Group", lastMessageAt: message.createdAt,
                unreadCount: 0, lastMessage: preview, archived: false, kind: .group))
        let expected = "Hi 👋 @Ada, @User 9, @Ada, @[uid:nope]"

        XCTAssertEqual(messagePreview(preview), expected)
        XCTAssertEqual(group.previewMessage, preview)
        XCTAssertEqual(group.previewSenderName(), "Ada")
    }

    func testDraftSummaryCopyAndEditIgnorePersonalMentionsInCode() throws {
        let text = "@[uid:2] `@[uid:2]` `@[uid:3]`"
        let message = try TimelineTestFixtures.message(
            id: 1, at: 1, text: text,
            fields: [
                "mentions": [
                    ["uid": 2, "gender": 0, "username": "Alice"],
                    ["uid": 3, "gender": 0, "username": "Bob"],
                ]
            ])
        let nodes = MessageSummaryContent.summary(message.replyPreview)
        XCTAssertEqual(
            MessageSummaryContent.plain(nodes, mentions: [], draftNames: [2: "小明"]),
            "@小明 @[uid:2] @[uid:3]")
        XCTAssertEqual(
            MessageMentions.plainText(text, mentions: message.mentions),
            "@Alice `@[uid:2]` `@[uid:3]`")
        XCTAssertTrue(MessageMentions.notifies(2, in: message))
        XCTAssertFalse(MessageMentions.notifies(3, in: message))
        XCTAssertTrue(message.replacingMessageText("`@[uid:2]`").mentions.isEmpty)
        let code = NSAttributedString(string: "```\n@al")
        XCTAssertNil(
            ComposerMentionText.query(in: code, selection: .init(location: code.length, length: 0)))
    }

    func testMessagePreviewCollapsesNewlineRunsWithoutChangingBodyOrOrdinarySpaces() throws {
        let body = "First\nsecond\r\n\r\nthird\n\n\n@[uid:2]\u{2028}\u{2029}last  words"
        let message = try TimelineTestFixtures.message(
            id: 1, at: 1,
            fields: [
                "message": body,
                "mentions": [["uid": 2, "gender": 0, "username": "Ada\n\nLovelace"]],
            ])
        XCTAssertEqual(
            messagePreview(message.replyPreview), "First second third @Ada Lovelace last  words")
        XCTAssertEqual(
            message.replyPreview.message, body,
            "Normalization is presentation-only; retain the original text.")
    }

    func testThreadPreviewUsesLatestReplyThenRootMessageFallback() throws {
        let root = try TimelineTestFixtures.message(id: 1, at: 1, text: "Root message")
            .replyPreview
        let reply = try TimelineTestFixtures.message(id: 2, at: 2, text: "Latest reply")
            .replyPreview

        func thread(lastReply: MessagePreview?) -> ConversationListItem {
            .thread(
                ThreadListItem(
                    chatId: "chat", chatName: "Parent chat", threadRootMessage: root,
                    lastReply: lastReply, replyCount: 1,
                    lastReplyAt: Date(timeIntervalSince1970: 2), unreadCount: 0,
                    subscribedAt: .distantPast, archived: false))
        }

        XCTAssertEqual(thread(lastReply: reply).title, "Root message")
        XCTAssertEqual(thread(lastReply: reply).previewMessage, reply)
        XCTAssertEqual(thread(lastReply: reply).previewSenderName(), "Ada")
        XCTAssertNil(thread(lastReply: reply).previewSenderName(parentKind: .dm))
        XCTAssertEqual(thread(lastReply: nil).previewMessage, root)
    }

    func testShareSummariesKeepServerTitlesLiteralAcrossCompactConsumers() throws {
        let url = "https://example.com/article"
        let title = "**Title** ||secret|| [label](https://other.example) @[uid:2]"
        let message = try TimelineTestFixtures.message(
            id: 1, at: 1, text: url,
            fields: [
                "metadata": ["linkPreviews": [["url": url, "status": "ready", "title": title]]]
            ])
        let preview = message.replyPreview
        let expected = AppLanguage.localized("[Share]") + title
        let nodes = MessageSummaryContent.summary(preview)
        XCTAssertEqual(messagePreview(preview), expected)
        let attributed = MessageSummaryContent.attributedText(
            nodes, mentions: [], font: .systemFont(ofSize: 15), color: .black)
        XCTAssertEqual(attributed.string, expected)
        XCTAssertFalse(MessageSummaryContent.containsSpoilers(nodes))
        XCTAssertNil(attributed.attribute(.underlineStyle, at: 0, effectiveRange: nil))
        let forwarded = ForwardedMessagePreviewResponse(
            originalMessageId: message.id, originalChatId: message.chatId,
            message: message.message, messageType: message.messageType,
            sender: message.sender, originalCreatedAt: message.createdAt, metadata: message.metadata
        )
        XCTAssertEqual(MessageSummaryContent.forwardedSummary(forwarded), expected)
        let thread = ConversationListItem.thread(
            ThreadListItem(
                chatId: "chat", chatName: "Parent", threadRootMessage: preview, lastReply: preview,
                replyCount: 1, lastReplyAt: message.createdAt, unreadCount: 0,
                subscribedAt: .distantPast, archived: false))
        XCTAssertEqual(thread.title, expected)
        XCTAssertEqual(thread.previewMessage.map(messagePreview), expected)
        XCTAssertEqual(message.message, url)
    }

    func testFormattedSummariesKeepStylesAndConcealSpoilersWithoutEmbeddedActions() throws {
        let message = try TimelineTestFixtures.message(
            id: 1, at: 1,
            text:
                "**bold** __italic__ ~~strike~~ `code` [label](https://example.com) ||secret|| @[uid:2]",
            fields: ["mentions": [["uid": 2, "gender": 0, "username": "**Ada**"]]])
        let preview = message.replyPreview
        let nodes = MessageSummaryContent.summary(preview)
        let attributed = MessageSummaryContent.attributedText(
            nodes, mentions: preview.mentions, font: .systemFont(ofSize: 15), color: .black)
        XCTAssertEqual(attributed.string, "bold italic strike code label secret @**Ada**")
        XCTAssertFalse(messagePreview(preview).contains("secret"))
        XCTAssertTrue(messagePreview(preview).hasSuffix("@**Ada**"))

        let source = attributed.string as NSString
        for value in ["bold", "italic", "code"] {
            let range = source.range(of: value)
            XCTAssertNotEqual(
                attributed.attribute(.font, at: range.location, effectiveRange: nil)
                    as? BubbleNativeFont,
                BubbleNativeFont.systemFont(ofSize: 15))
        }
        let link = source.range(of: "label")
        XCTAssertNotNil(
            attributed.attribute(.underlineStyle, at: link.location, effectiveRange: nil))
        let strike = source.range(of: "strike")
        XCTAssertNotNil(
            attributed.attribute(.strikethroughStyle, at: strike.location, effectiveRange: nil))
        let secret = source.range(of: "secret")
        XCTAssertNotNil(
            attributed.attribute(.bubbleSpoiler, at: secret.location, effectiveRange: nil))
        attributed.enumerateAttribute(.link, in: NSRange(location: 0, length: attributed.length)) {
            value, _, _ in XCTAssertNil(value)
        }
        let layout = MessageSummaryLayout()
        layout.update(attributed, lineLimit: 1)
        XCTAssertTrue(layout.hasSpoilers)
        XCTAssertTrue(layout.manager.revealedSpoilers.isEmpty)
    }

    func testSummaryCodeReusesCallerContrastWithoutEnablingConcealedLinks() throws {
        let message = try TimelineTestFixtures.message(
            id: 1, at: 1,
            text:
                "plain **__`code`__** **[label](https://example.com)** [book `linked`](https://example.com) ||__`secret`__|| @[uid:2]",
            fields: ["mentions": [["uid": 2, "gender": 0, "username": "Ada"]]])
        let preview = message.replyPreview
        let nodes = MessageSummaryContent.summary(preview)
        let layout = MessageSummaryLayout()

        func components(_ color: BubbleNativeColor) throws -> [CGFloat] {
            #if os(macOS)
                let resolved = try XCTUnwrap(color.usingColorSpace(.sRGB))
                return [
                    resolved.redComponent, resolved.greenComponent, resolved.blueComponent,
                    resolved.alphaComponent,
                ]
            #else
                var red: CGFloat = 0
                var green: CGFloat = 0
                var blue: CGFloat = 0
                var alpha: CGFloat = 0
                XCTAssertTrue(color.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
                return [red, green, blue, alpha]
            #endif
        }
        func assertContrast(_ caller: BubbleNativeColor) throws {
            let expected = try components(caller)
            let source = layout.storage.string as NSString
            for value in ["plain", "code", "label", "linked", "secret", "@Ada"] {
                let index = source.range(of: value).location
                let foreground = try XCTUnwrap(
                    layout.storage.attribute(.foregroundColor, at: index, effectiveRange: nil)
                        as? BubbleNativeColor)
                let actual = try components(foreground)
                for channel in expected.indices {
                    XCTAssertEqual(actual[channel], expected[channel], accuracy: 0.001, value)
                }
                if ["code", "linked", "secret"].contains(value) {
                    let background = try XCTUnwrap(
                        layout.storage.attribute(.backgroundColor, at: index, effectiveRange: nil)
                            as? BubbleNativeColor)
                    let surface = try components(background)
                    for channel in 0..<3 {
                        XCTAssertEqual(surface[channel], expected[channel], accuracy: 0.001, value)
                    }
                    XCTAssertEqual(surface[3], expected[3] * 0.1, accuracy: 0.001, value)
                }
            }
            let secret = source.range(of: "secret").location
            XCTAssertTrue(layout.manager.isConcealed(at: secret))
            XCTAssertTrue(layout.manager.revealedSpoilers.isEmpty)
        }

        // Reusing the same preview graph must not retain selected-white code in a dimmed quote.
        for caller in [BubbleNativeColor.white, bubbleLabelColor.withAlphaComponent(0.7)] {
            layout.update(
                MessageSummaryContent.attributedText(
                    nodes, mentions: preview.mentions, font: .systemFont(ofSize: 15), color: caller),
                lineLimit: 1)
            XCTAssertEqual(layout.storage.string, "plain code label book linked secret @Ada")
            let codeIndex = (layout.storage.string as NSString).range(of: "code").location
            let codeFont = try XCTUnwrap(
                layout.storage.attribute(.font, at: codeIndex, effectiveRange: nil)
                    as? BubbleNativeFont)
            #if os(macOS)
                let traits = NSFontManager.shared.traits(of: codeFont)
                XCTAssertTrue(traits.contains(.boldFontMask))
                XCTAssertTrue(traits.contains(.italicFontMask))
            #else
                let traits = codeFont.fontDescriptor.symbolicTraits
                XCTAssertTrue(traits.contains(.traitBold))
                XCTAssertTrue(traits.contains(.traitItalic))
            #endif
            for dark in [false, true] {
                #if os(macOS)
                    var failure: Error?
                    NSAppearance(named: dark ? .darkAqua : .aqua)!
                        .performAsCurrentDrawingAppearance {
                            do { try assertContrast(caller) } catch { failure = error }
                        }
                    if let failure { throw failure }
                #else
                    var failure: Error?
                    UITraitCollection(userInterfaceStyle: dark ? .dark : .light).performAsCurrent {
                        do { try assertContrast(caller) } catch { failure = error }
                    }
                    if let failure { throw failure }
                #endif
            }
            layout.storage.enumerateAttributes(
                in: NSRange(location: 0, length: layout.storage.length)
            ) { attributes, _, _ in
                for key in [
                    NSAttributedString.Key.link, .bubbleURL, .bubbleMentionID, .bubbleMentionTint,
                ] {
                    XCTAssertNil(attributes[key])
                }
            }
        }
    }

}

@MainActor
enum ScopeTestFixtures {
    static func thread(
        chatID: String = "chat", id: UInt64, at: TimeInterval = 40, archived: Bool = false,
        unreadCount: Int64 = 0
    ) throws -> ThreadListItem {
        let message = try TimelineTestFixtures.message(id: id, chatID: chatID, at: 1)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let preview = try decoder.decode(MessagePreview.self, from: encoder.encode(message))
        return ThreadListItem(
            chatId: chatID, chatName: "Parent", chatAvatar: nil, threadRootMessage: preview,
            lastReply: nil, replyCount: 1,
            lastReplyAt: Date(timeIntervalSince1970: at),
            unreadCount: unreadCount, lastReadMessageId: nil,
            subscribedAt: Date(timeIntervalSince1970: 0),
            archived: archived)
    }
}

#if os(macOS)
    extension ConversationScopeTests {
        func testScrollerDetachStopsReconciliationWithoutLosingReplacementPolicy() async throws {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let root = try XCTUnwrap(window.contentView)
            let originalHost = NSView(frame: root.bounds)
            let replacementHost = NSView(frame: root.bounds)
            let scroll = NSScrollView(frame: root.bounds)
            let nextScroll = NSScrollView(frame: root.bounds)
            for view in [originalHost, replacementHost, scroll, nextScroll] {
                root.addSubview(view)
            }
            scroll.scrollerStyle = .legacy
            scroll.autohidesScrollers = false
            let policy = ChatListOverlayScrollerScope()
            defer { policy.detach(replacementHost) }
            policy.attach(scroll, from: originalHost)
            policy.detach(originalHost)

            // A departing tree must no longer receive native layout mutations,
            // even if its previously queued reconciliation has not run.
            scroll.scrollerStyle = .legacy
            scroll.autohidesScrollers = false
            policy.reconcile()
            XCTAssertEqual(scroll.scrollerStyle, .legacy)
            XCTAssertFalse(scroll.autohidesScrollers)

            policy.attach(scroll, from: replacementHost)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
            XCTAssertEqual(scroll.scrollerStyle, .overlay)
            XCTAssertTrue(scroll.autohidesScrollers)

            // The stale detach must not clear the replacement's original policy.
            // Switching live native view restores that policy, not overlay defaults.
            policy.attach(nextScroll, from: replacementHost)
            XCTAssertEqual(scroll.scrollerStyle, .legacy)
            XCTAssertFalse(scroll.autohidesScrollers)
        }
    }
#endif
