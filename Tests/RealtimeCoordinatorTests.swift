import ChahuaAPI
import Combine
import Foundation
import XCTest

@testable import chahua_apple

#if os(macOS)
    import AppKit
#endif

@MainActor
final class RealtimeCoordinatorTests: XCTestCase {
    func testSyncHelloSendsFinalManifestAndWaitsForResumed() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let socket = RealtimeTestSocket()
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {})
        defer { coordinator.setSession(uid: nil) }
        coordinator.setSession(uid: 1)
        await socket.emit(.messageSyncHello(1))
        await eventually { await socket.frames.contains(.resume([], true, nil)) }
        XCTAssertFalse(store.syncResumed)
        await socket.emit(.messageSyncResumed)
        await eventually { store.syncResumed }
    }

    func testUnreadHelloIsIndependentAndSuppressesBothLegacyWatches() async {
        let api = RealtimeTestHTTP()
        await api.setUnreadSnapshot(
            .init(
                sharedRevision: 1, personalRevision: 1, complete: true, collections: [],
                contributions: []))
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket])
        let coordinator = RealtimeCoordinator(provider: provider, store: store, onInvalidToken: {})
        defer { coordinator.setSession(uid: nil) }
        coordinator.setSession(uid: 1)
        await socket.emit(.messageSyncHello(1))
        await eventually { await socket.frames.contains(.resume([], true, nil)) }
        let watchesAfterMessageHello = await socket.unreadWatches.count
        let statesAfterMessageHello = await socket.stateWatches.count
        let requested = await provider.unreadCapabilities
        XCTAssertEqual(requested, [1])
        XCTAssertEqual(watchesAfterMessageHello, 0)
        XCTAssertEqual(statesAfterMessageHello, 0)

        await socket.emit(.unreadSyncHello(1))
        await socket.emit(.messageSyncResumed)
        await eventually { store.state.appBadgeCount == 0 && store.state.mainUnread != nil }
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        store.setConversationStateScope([.init(chatId: "1")], for: UUID())
        await eventually { await socket.frames.contains(.appState(.active)) }
        let legacyUnread = await socket.unreadWatches.count
        let legacyStates = await socket.stateWatches.count
        XCTAssertEqual(legacyUnread, 0)
        XCTAssertEqual(legacyStates, 0)
    }

    func testUnreadOnlyHelloDoesNotRequireMessageSync() async {
        let api = RealtimeTestHTTP()
        await api.setUnreadSnapshot(
            .init(
                sharedRevision: 1, personalRevision: 1, complete: true, collections: [],
                contributions: []))
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let socket = RealtimeTestSocket()
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {})
        defer { coordinator.setSession(uid: nil) }
        coordinator.setSession(uid: 1)
        await socket.emit(.unreadSyncHello(1))
        await eventually { store.state.mainUnread != nil }
        XCTAssertEqual(store.syncMode, .legacy)
        let oldWatches = await socket.unreadWatches
        XCTAssertTrue(oldWatches.isEmpty)
    }

    func testFirstPongSelectsLegacyAndLateHelloReconnectsInSyncMode() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let legacy = RealtimeTestSocket()
        let upgraded = RealtimeTestSocket()
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [legacy, upgraded]), store: store,
            onInvalidToken: {},
            sleep: { duration in
                if duration != .seconds(1) { try await Task.sleep(for: duration) }
            }, jitter: { 0 })
        defer { coordinator.setSession(uid: nil) }
        coordinator.setSession(uid: 1)
        await legacy.emit(.pong)
        await eventually { store.syncMode == .legacy }
        await legacy.emit(.messageSyncHello(1))
        await upgraded.emit(.messageSyncHello(1))
        await eventually { await upgraded.frames.contains(.resume([], true, nil)) }
        let rejected = await legacy.closed
        XCTAssertTrue(rejected)
    }

    func testGroupDiscoveryUsesCommittedCheckpointAcrossReconnectAndReset() async throws {
        let (store, cache) = try makeSyncStore(RealtimeTestHTTP())
        defer { store.endMessageSyncAttempt() }
        cache.setSession(uid: 1)
        try await cache.resetSyncChat(chatID: "chat", cursor: "base", purge: false)
        let discovery = store.threadDiscovery
        discovery.watch("chat")
        let first = RealtimeTestSocket()
        store.beginMessageSyncAttempt(1, socket: first)
        try await store.startMessageSync()
        try await store.applyMessageSync(.messageSyncResumed, currentUserID: 1)
        await eventually { await first.frames.contains(.discovery(1, "chat", false)) }

        let now = Date(timeIntervalSince1970: 100)
        let item = ActiveThread(
            threadRootId: MessageID(7), rootPreview: nil, replyCount: 1,
            activity: .init(lastReplyAt: now, activeUntil: now.addingTimeInterval(300)))
        let snapshot = ThreadDiscoverySnapshot(
            requestID: 1, chatID: "chat", at: "base", serverNow: now, items: [item])
        try await store.applyMessageSync(.threadDiscoverySnapshot(snapshot), currentUserID: 1)
        try await store.applyMessageSync(
            .messageSyncBatch(
                .init(
                    chatID: "chat", from: "base", to: "new",
                    changes: [.delete(messageID: MessageID(8), threadRootID: item.id)])),
            currentUserID: 1)
        XCTAssertEqual(discovery.items, [item])

        let second = RealtimeTestSocket()
        store.beginMessageSyncAttempt(2, socket: second)
        try await store.startMessageSync()
        let resumed = await second.frames.contains(
            .resume([.init(chatID: "chat", cursor: "new")], true, nil, "chat"))
        XCTAssertTrue(resumed)
        try await store.applyMessageSync(
            .messageSyncReset(chatID: "chat", cursor: "fresh", reason: .expired), currentUserID: 1)
        try await store.applyMessageSync(.messageSyncResumed, currentUserID: 1)
        await eventually { await second.frames.contains(.discovery(2, "chat", false)) }
        try await store.applyMessageSync(.threadDiscoverySnapshot(snapshot), currentUserID: 1)
        XCTAssertTrue(discovery.items.isEmpty)
        try await store.applyMessageSync(
            .threadDiscoverySnapshot(
                .init(
                    requestID: 2, chatID: "chat",
                    at: "new", serverNow: now, items: [item])), currentUserID: 1)
        XCTAssertTrue(discovery.failed)
        XCTAssertTrue(discovery.items.isEmpty)
        discovery.watch(nil)
        await eventually { await second.frames.contains(.discovery(3, "chat", true)) }
    }

    func testSyncPageWaitsForResumeAndReturnsItsCheckpoint() async throws {
        let api = RealtimeTestHTTP()
        let socket = RealtimeTestSocket()
        let (store, cache) = try makeSyncStore(api)
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {})
        defer { coordinator.setSession(uid: nil) }
        coordinator.setSession(uid: 1)
        try await cache.resetSyncChat(chatID: "chat", cursor: "base", purge: false)
        await socket.emit(.messageSyncHello(1))
        let manifest = MessageSyncCheckpoint(chatID: "chat", cursor: "base")
        await eventually { await socket.frames.contains(.resume([manifest], true, nil)) }

        let query = ListMessagesQuery(max: 50)
        let page = Task { try await store.fetchMessages(chatID: "chat", query: query) }
        defer { page.cancel() }
        for _ in 0..<20 { await Task.yield() }
        let sentBeforeResume = await socket.frames.contains(.syncPage(1, "chat", query))
        XCTAssertFalse(sentBeforeResume)
        await socket.emit(.messageSyncReady(chatID: "chat", cursor: "base"))
        await socket.emit(.messageSyncResumed)
        await eventually { await socket.frames.contains(.syncPage(1, "chat", query)) }
        await socket.emit(
            .messageSyncPageResult(
                .init(
                    requestID: 1, chatID: "chat", at: "base", page: .init(messages: []))))
        let result = try await page.value
        XCTAssertEqual(result.at, "base")
        XCTAssertEqual(result.journalFloor, store.conversationMessages.receiveRevision)
        XCTAssertTrue(result.response.messages.isEmpty)
    }

    func testMismatchedSyncBatchClosesAndResumesFromSavedCheckpoint() async throws {
        let api = RealtimeTestHTTP()
        let (store, cache) = try makeSyncStore(api)
        let first = RealtimeTestSocket()
        let second = RealtimeTestSocket()
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [first, second]), store: store,
            onInvalidToken: {},
            sleep: { duration in
                if duration != .seconds(1) { try await Task.sleep(for: duration) }
            }, jitter: { 0 })
        defer { coordinator.setSession(uid: nil) }
        coordinator.setSession(uid: 1)
        try await cache.resetSyncChat(chatID: "chat", cursor: "base", purge: false)
        let manifest = [MessageSyncCheckpoint(chatID: "chat", cursor: "base")]
        await first.emit(.messageSyncHello(1))
        await eventually { await first.frames.contains(.resume(manifest, true, nil)) }
        await first.emit(
            .messageSyncBatch(.init(chatID: "chat", from: "wrong", to: "next", changes: [])))
        await second.emit(.messageSyncHello(1))
        await eventually { await second.frames.contains(.resume(manifest, true, nil)) }
        let closed = await first.closed
        XCTAssertTrue(closed)
    }

    private func makeSyncStore(_ api: RealtimeTestHTTP) throws -> (ChatStore, AccountHistoryCache) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let db = try ChahuaLocalStore(directory: directory, userID: 1)
        let owner = AccountLocalStoreOwner { _ in db }
        owner.setSession(uid: 1)
        let cache = AccountHistoryCache(owner: owner)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), historyCache: cache,
            onInvalidToken: {})
        return (store, cache)
    }

    func testLanguageDraftSelectionAndRevertNeverWritePreferences() throws {
        let namespace = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        defer { defaults.removePersistentDomain(forName: namespace) }
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = LanguageSettingsModel(store: store, defaults: defaults)
        XCTAssertEqual(model.selection, .system)
        XCTAssertFalse(model.isDirty)
        for language in AppLanguage.allCases {
            model.choose(language)
            XCTAssertEqual(model.selection, language)
            XCTAssertNil(defaults.string(forKey: AppLanguage.storageKey))
        }
        model.revert()
        XCTAssertEqual(model.selection, .system)
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.save())
        XCTAssertTrue(defaults.persistentDomain(forName: namespace)?.isEmpty ?? true)
    }

    func testLanguageDiscardLeavesPreferencesUnwrittenAndReopensPersistedSelection() throws {
        let namespace = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        defer { defaults.removePersistentDomain(forName: namespace) }
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = LanguageSettingsModel(store: store, defaults: defaults)
        model.choose(.traditionalChinese)
        XCTAssertTrue(model.isDirty)
        model.discardChanges()
        XCTAssertEqual(model.selection, .system)
        XCTAssertFalse(model.isDirty)
        XCTAssertTrue(defaults.persistentDomain(forName: namespace)?.isEmpty ?? true)
        let reopened = LanguageSettingsModel(store: store, defaults: defaults)
        XCTAssertEqual(reopened.selection, .system)
    }

    func testLanguageExplicitSaveCommitsAppWidePreferenceAndAdoptsBaseline() throws {
        let namespace = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        defer { defaults.removePersistentDomain(forName: namespace) }
        defaults.set(AppLanguage.english.rawValue, forKey: AppLanguage.storageKey)
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = LanguageSettingsModel(store: store, defaults: defaults)
        model.choose(.simplifiedChinese)
        XCTAssertEqual(
            defaults.string(forKey: AppLanguage.storageKey), AppLanguage.english.rawValue)
        XCTAssertTrue(model.save())
        XCTAssertEqual(
            defaults.string(forKey: AppLanguage.storageKey), AppLanguage.simplifiedChinese.rawValue)
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.save())
        let anotherStore = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let reopened = LanguageSettingsModel(store: anotherStore, defaults: defaults)
        XCTAssertEqual(reopened.selection, .simplifiedChinese)
    }

    func testPresenceDraftSelectionAndRevertDoNotWrite() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = PresencePrivacySettingsModel(store: store)
        XCTAssertFalse(model.canSave)
        let unloadedSave = await model.save()
        XCTAssertFalse(unloadedSave)
        model.chooseVisibility(.nobody)
        XCTAssertNil(model.visibility)
        await model.load()
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.isDirty)
        model.chooseVisibility(.nobody)
        XCTAssertTrue(model.isDirty)
        XCTAssertTrue(model.canSave)
        model.revert()
        XCTAssertEqual(model.visibility, .everyone)
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.canSave)
        let cleanSave = await model.save()
        XCTAssertFalse(cleanSave)
        let writes = await api.presenceUpdateCount
        XCTAssertEqual(writes, 0)
    }

    func testPresenceExplicitSaveRejectsRepeatedSaveAndAdoptsBaseline() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = PresencePrivacySettingsModel(store: store)
        await model.load()
        model.chooseVisibility(.nobody)
        await api.holdNextPresenceUpdate()
        let saving = Task { await model.save() }
        await eventually { await api.hasHeldPresenceUpdate }
        XCTAssertTrue(model.isSaving)
        XCTAssertFalse(model.canSave)
        model.revert()
        XCTAssertEqual(model.visibility, .nobody)
        let repeatedSave = await model.save()
        XCTAssertFalse(repeatedSave)
        await model.load()
        XCTAssertEqual(model.visibility, .nobody)
        await api.releasePresenceUpdate()
        let saved = await saving.value
        XCTAssertTrue(saved)
        XCTAssertFalse(model.isSaving)
        XCTAssertFalse(model.isDirty)
        XCTAssertNil(model.saveError)
        XCTAssertFalse(model.canSave)
        let cleanSave = await model.save()
        XCTAssertFalse(cleanSave)
        let writes = await api.presenceUpdateCount
        XCTAssertEqual(writes, 1)
    }

    func testPresenceExplicitSaveRetainsFailedDraftAndRetries() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = PresencePrivacySettingsModel(store: store)
        await model.load()
        store.setRealtimeStatus(.connected)
        store.setPresenceScope(PresenceScope(userIDs: [2]), for: UUID())
        store.beginPresenceRequest(1)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: 1, users: [UserPresenceResponse(uid: 2, online: true)], groups: [])),
            currentUserID: 1)
        await api.setPresenceUpdateError(.unavailable)
        model.chooseVisibility(.friends)
        let failed = await model.save()
        XCTAssertFalse(failed)
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.visibility, .friends)
        XCTAssertNotNil(model.saveError)
        XCTAssertFalse(model.isSaving)
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.online, true)

        await api.setPresenceUpdateError(nil)
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.visibility, .friends)
        XCTAssertNil(model.saveError)
        XCTAssertFalse(model.isSaving)
        XCTAssertNil(store.presence.snapshot.userPresence[2])
    }

    func testPresenceRevertClearsFailedDraftWithoutWriting() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = PresencePrivacySettingsModel(store: store)
        await model.load()
        model.chooseVisibility(.nobody)
        await api.setPresenceUpdateError(.unavailable)
        let saved = await model.save()
        XCTAssertFalse(saved)
        XCTAssertTrue(model.isDirty)
        XCTAssertNotNil(model.saveError)
        model.revert()
        XCTAssertEqual(model.visibility, .everyone)
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.canSave)
        XCTAssertNil(model.saveError)
        let cleanSave = await model.save()
        XCTAssertFalse(cleanSave)
        let writes = await api.presenceUpdateCount
        XCTAssertEqual(writes, 1)
    }

    func testPresenceCancelledSaveCannotReportSuccessOrAdoptBaseline() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = PresencePrivacySettingsModel(store: store)
        await model.load()
        model.chooseVisibility(.nobody)
        await api.holdNextPresenceUpdate()
        let saving = Task { await model.save() }
        await eventually { await api.hasHeldPresenceUpdate }
        saving.cancel()
        await api.releasePresenceUpdate()
        let saved = await saving.value
        XCTAssertFalse(saved)
        XCTAssertFalse(model.isSaving)
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.visibility, .nobody)
        XCTAssertNil(model.saveError)
    }

    func testPresenceAccountResetRejectsLateSaveAndRequiresNewLoad() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = PresencePrivacySettingsModel(store: store)
        await model.load()
        model.chooseVisibility(.nobody)
        await api.holdNextPresenceUpdate()
        let saving = Task { await model.save() }
        await eventually { await api.hasHeldPresenceUpdate }
        store.reset()
        XCTAssertNil(model.visibility)
        XCTAssertFalse(model.canSave)
        await api.releasePresenceUpdate()
        let saved = await saving.value
        XCTAssertFalse(saved)
        XCTAssertEqual(model.loadPhase, .idle)
        XCTAssertNil(model.visibility)
        XCTAssertFalse(model.isSaving)
        await model.load()
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.isDirty)
    }

    func testReadReceiptDraftSelectionAndRevertDoNotWrite() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = ReadReceiptPrivacySettingsModel(store: store)
        XCTAssertFalse(model.canSave)
        let unloadedSave = await model.save()
        XCTAssertFalse(unloadedSave)
        await model.choose(.visibility(.nobody))
        XCTAssertNil(model.selection)
        await model.load()
        XCTAssertFalse(model.canSave)
        await model.choose(.visibility(.nobody))
        XCTAssertTrue(model.isDirty)
        XCTAssertTrue(model.canSave)
        model.revert()
        XCTAssertEqual(model.selection, .visibility(.friends))
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.canSave)
        let cleanSave = await model.save()
        XCTAssertFalse(cleanSave)
        let writes = await api.receiptUpdateCount
        XCTAssertEqual(writes, 0)
    }

    func testReadReceiptExplicitSaveRetainsFailedDraftAndAdoptsSuccessfulBaseline() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = ReadReceiptPrivacySettingsModel(store: store)
        await model.load()
        await model.choose(.visibility(.nobody))
        await api.setReceiptUpdateError(.unavailable)
        let failed = await model.save()
        XCTAssertFalse(failed)
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.selection, .visibility(.nobody))
        XCTAssertNotNil(model.saveError)
        XCTAssertFalse(model.isSaving)
        model.revert()
        XCTAssertEqual(model.selection, .visibility(.friends))
        let failedWrites = await api.receiptUpdateCount
        XCTAssertEqual(failedWrites, 1)
        XCTAssertNil(model.saveError)
        XCTAssertFalse(model.isDirty)
        await model.choose(.visibility(.nobody))
        await api.setReceiptUpdateError(nil)
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.selection, .visibility(.nobody))
        XCTAssertNil(model.saveError)
        XCTAssertFalse(model.canSave)
        let cleanSave = await model.save()
        XCTAssertFalse(cleanSave)
        let writes = await api.receiptUpdateCount
        XCTAssertEqual(writes, 2)
    }

    func testReadReceiptCancelledSaveCannotReportSuccessOrAdoptBaseline() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = ReadReceiptPrivacySettingsModel(store: store)
        await model.load()
        await model.choose(.visibility(.nobody))
        await api.holdNextReceiptUpdate()
        let saving = Task { await model.save() }
        await eventually { await api.hasHeldReceiptUpdate }
        model.revert()
        XCTAssertEqual(model.selection, .visibility(.nobody))
        let repeatedSave = await model.save()
        XCTAssertFalse(repeatedSave)
        saving.cancel()
        await api.releaseReceiptUpdate()
        let saved = await saving.value
        XCTAssertFalse(saved)
        XCTAssertFalse(model.isSaving)
        XCTAssertTrue(model.isDirty)
        XCTAssertNil(model.saveError)
    }

    func testReadReceiptAccountChangeRejectsLateSaveAndRequiresNewLoad() async throws {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        store.currentUserProfile = try await api.authenticate(candidateJWT: "1")
        let model = ReadReceiptPrivacySettingsModel(store: store)
        await model.load()
        await model.choose(.visibility(.nobody))
        await api.holdNextReceiptUpdate()
        let saving = Task { await model.save() }
        await eventually { await api.hasHeldReceiptUpdate }
        store.currentUserProfile = try await api.authenticate(candidateJWT: "2")
        XCTAssertNil(model.selection)
        XCTAssertFalse(model.canSave)
        await api.releaseReceiptUpdate()
        let saved = await saving.value
        XCTAssertFalse(saved)
        XCTAssertNil(model.selection)
        XCTAssertEqual(model.loadPhase, .idle)
        XCTAssertFalse(model.isSaving)
        await model.load()
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.isDirty)
    }

    func testPrivacySaveClearsIndividualPresenceAndRefreshesUnchangedWatch() async throws {
        let socket = RealtimeTestSocket()
        let api = RealtimeTestHTTP()
        let clock = RealtimeTestClock()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        store.setPresenceScope(PresenceScope(userIDs: [2], chatIDs: ["7"]), for: UUID())
        await eventually { await socket.latestWatch != nil }
        let initialWatch = await socket.latestWatch
        let initialID = try XCTUnwrap(initialWatch?.requestID)
        let user = UserPresenceResponse(uid: 2, online: true)
        let group = GroupPresenceResponse(chatId: "7", memberCount: 8, onlineCount: 3)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(requestId: initialID, users: [user], groups: [group])),
            currentUserID: 1)
        var groupCounts: [UInt32?] = []
        let observation = store.presence.$snapshot.sink {
            groupCounts.append($0.groupPresence["7"]?.onlineCount)
        }
        let saved = try await store.updatePresenceSettings(visibility: .nobody)
        XCTAssertEqual(saved.visibility, .nobody)
        XCTAssertNil(store.presence.snapshot.userPresence[2])
        XCTAssertEqual(store.presence.snapshot.groupPresence["7"], group)
        await eventually { await socket.latestWatch.map { $0.requestID > initialID } == true }
        let refreshedWatch = await socket.latestWatch
        let refreshedID = try XCTUnwrap(refreshedWatch?.requestID)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(requestId: initialID, users: [user], groups: [group])),
            currentUserID: 1)
        XCTAssertNil(
            store.presence.snapshot.userPresence[2],
            "An old snapshot must not restore privacy-invalidated status.")
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(requestId: refreshedID, users: [], groups: [group])),
            currentUserID: 1)
        XCTAssertNil(store.presence.snapshot.userPresence[2])
        XCTAssertTrue(
            groupCounts.allSatisfy { $0 == 3 }, "Privacy changes must not hide group counts.")
        withExtendedLifetime(observation) {}
    }

    func testFailedPrivacySaveKeepsCurrentPresenceWatchValid() async throws {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        store.setRealtimeStatus(.connected)
        store.setPresenceScope(PresenceScope(userIDs: [2]), for: UUID())
        store.beginPresenceRequest(1)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: 1, users: [UserPresenceResponse(uid: 2, online: true)], groups: [])),
            currentUserID: 1)
        await api.setPresenceUpdateError(.unavailable)
        do {
            _ = try await store.updatePresenceSettings(visibility: .nobody)
            XCTFail("Rejected settings must not be reported as saved.")
        } catch APIError.unavailable {}
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.online, true)
        let lastSeen = Date(timeIntervalSince1970: 1_800_000_000)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: 1,
                    users: [UserPresenceResponse(uid: 2, online: false, lastSeenAt: lastSeen)],
                    groups: [])),
            currentUserID: 1)
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.lastSeenAt, lastSeen)
    }

    func testOldAccountPrivacySaveCannotInvalidateNewAccountPresence() async throws {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        await api.holdNextPresenceUpdate()
        let saving = Task { try await store.updatePresenceSettings(visibility: .nobody) }
        await eventually { await api.hasHeldPresenceUpdate }
        store.reset()
        store.setRealtimeStatus(.connected)
        store.setPresenceScope(PresenceScope(userIDs: [3]), for: UUID())
        store.beginPresenceRequest(2)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: 2, users: [UserPresenceResponse(uid: 3, online: true)], groups: [])),
            currentUserID: 2)
        await api.releasePresenceUpdate()
        do {
            _ = try await saving.value
            XCTFail("An old account's save must not publish into the new session.")
        } catch is CancellationError {}
        XCTAssertEqual(store.presence.snapshot.userPresence[3]?.online, true)
        await store.applyRealtimeEvent(
            .presenceSnapshot(PresenceSnapshotPayload(requestId: 2, users: [], groups: [])),
            currentUserID: 2)
        XCTAssertNil(
            store.presence.snapshot.userPresence[3], "The new account's watch must remain usable.")
    }

    func testPresenceRefreshKeepsOverlappingStatusVisibleUntilReplacement() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        store.setRealtimeStatus(.connected)
        let consumer = UUID()
        store.setPresenceScope(PresenceScope(userIDs: [2], chatIDs: ["7"]), for: consumer)
        store.beginPresenceRequest(1)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: 1, users: [UserPresenceResponse(uid: 2, online: true)],
                    groups: [GroupPresenceResponse(chatId: "7", memberCount: 8, onlineCount: 3)])),
            currentUserID: 1)

        var onlineStates: [Bool?] = []
        var onlineCounts: [UInt32?] = []
        var listStatePublications = 0
        let listObservation = store.$state.dropFirst().sink { _ in listStatePublications += 1 }
        let observation = store.presence.$snapshot.sink { state in
            onlineStates.append(state.userPresence[2]?.online)
            onlineCounts.append(state.groupPresence["7"]?.onlineCount)
        }
        // Scrolling another peer into view must not hide an existing dot or subtitle.
        // Mounting a replacement consumer can transiently empty the aggregate.
        store.removePresenceScope(for: consumer)
        store.setPresenceScope(PresenceScope(userIDs: [2, 3], chatIDs: ["7"]), for: consumer)
        store.beginPresenceRequest(2)
        await store.applyRealtimeEvent(
            .presenceSnapshot(PresenceSnapshotPayload(requestId: 1, users: [], groups: [])),
            currentUserID: 1)
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.online, true)
        XCTAssertEqual(store.presence.snapshot.groupPresence["7"]?.onlineCount, 3)
        XCTAssertNil(
            store.presence.snapshot.userPresence[3],
            "New peers stay unknown until the snapshot arrives.")

        let lastSeen = Date(timeIntervalSince1970: 1_800_000_000)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: 2,
                    users: [
                        UserPresenceResponse(uid: 2, online: false, lastSeenAt: lastSeen),
                        UserPresenceResponse(uid: 3, online: true),
                    ],
                    groups: [GroupPresenceResponse(chatId: "7", memberCount: 8, onlineCount: 4)])),
            currentUserID: 1)
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.online, false)
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.lastSeenAt, lastSeen)
        XCTAssertEqual(store.presence.snapshot.groupPresence["7"]?.onlineCount, 4)
        XCTAssertTrue(
            onlineStates.allSatisfy { $0 != nil }, "Refresh must not publish a hidden dot.")
        XCTAssertTrue(onlineCounts.allSatisfy { $0 != nil }, "Refresh must not hide group counts.")
        withExtendedLifetime(observation) {}

        store.setPresenceScope(PresenceScope(userIDs: [3]), for: consumer)
        store.beginPresenceRequest(3)
        XCTAssertNil(store.presence.snapshot.userPresence[2])
        XCTAssertTrue(store.presence.snapshot.groupPresence.isEmpty)
        XCTAssertEqual(store.presence.snapshot.userPresence[3]?.online, true)
        XCTAssertEqual(listStatePublications, 0, "The visible list must not rebuild for presence.")
        withExtendedLifetime(listObservation) {}
    }

    func testPresenceSnapshotsRejectOldScopesAndReplaceMissingUsers() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        store.setRealtimeStatus(.connected)
        let consumer = UUID()
        store.setPresenceScope(PresenceScope(userIDs: [2], chatIDs: ["7"]), for: consumer)
        store.beginPresenceRequest(1)
        let user = UserPresenceResponse(uid: 2, online: true, lastSeenAt: nil)
        let group = GroupPresenceResponse(chatId: "7", memberCount: 8, onlineCount: 3)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(requestId: 1, users: [user], groups: [group])),
            currentUserID: 1)
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.online, true)
        XCTAssertEqual(store.presence.snapshot.groupPresence["7"]?.onlineCount, 3)

        store.setPresenceScope(PresenceScope(userIDs: [3]), for: consumer)
        store.beginPresenceRequest(2)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(requestId: 1, users: [user], groups: [group])),
            currentUserID: 1)
        XCTAssertTrue(store.presence.snapshot.userPresence.isEmpty)
        XCTAssertTrue(store.presence.snapshot.groupPresence.isEmpty)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: 2,
                    users: [UserPresenceResponse(uid: 3, online: true, lastSeenAt: nil)],
                    groups: [])),
            currentUserID: 1)
        await store.applyRealtimeEvent(
            .presenceSnapshot(PresenceSnapshotPayload(requestId: 2, users: [], groups: [])),
            currentUserID: 1)
        XCTAssertNil(
            store.presence.snapshot.userPresence[3],
            "An omitted user must lose its previous online dot.")
        store.setForegroundActive(false)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: 2, users: [.init(uid: 3, online: true)], groups: [])),
            currentUserID: 1)
        XCTAssertEqual(store.presence.snapshot.userPresence[3]?.online, true)
        XCTAssertTrue(store.presence.snapshot.groupPresence.isEmpty)
    }

    func testPresenceWatchResubscribesAfterReconnectAndForeground() async throws {
        let first = RealtimeTestSocket()
        let second = RealtimeTestSocket()
        let clock = RealtimeTestClock()
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [first, second]), store: store,
            onInvalidToken: {}, sleep: { try await clock.sleep($0) }, jitter: { 0 })
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        let consumer = UUID()
        store.setPresenceScope(PresenceScope(userIDs: [2], chatIDs: ["7"]), for: consumer)
        await eventually { await first.latestWatch?.userIDs == [2] }
        let firstWatch = await first.latestWatch
        let firstID = try XCTUnwrap(firstWatch?.requestID)
        await first.emit(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: firstID,
                    users: [UserPresenceResponse(uid: 2, online: true, lastSeenAt: nil)], groups: []
                )))
        await eventually { store.presence.snapshot.userPresence[2]?.online == true }
        await first.close()
        await eventually { await clock.hasSleep(seconds: 1) }
        XCTAssertTrue(store.presence.snapshot.userPresence.isEmpty)
        await clock.advance(seconds: 1)
        await eventually { await second.latestWatch?.userIDs == [2] }
        let secondWatch = await second.latestWatch
        let secondID = try XCTUnwrap(secondWatch?.requestID)
        XCTAssertGreaterThan(secondID, firstID)
        let user = UserPresenceResponse(uid: 2, online: true)
        let group = GroupPresenceResponse(chatId: "7", memberCount: 8, onlineCount: 3)
        await second.emit(
            .presenceSnapshot(
                .init(requestId: secondID, users: [user], groups: [group])))
        await eventually { store.presence.snapshot.groupPresence["7"]?.onlineCount == 3 }

        coordinator.setSceneActive(id: scene, active: false)
        await eventually { await second.frames.last == .appState(.inactive) }
        XCTAssertEqual(store.presence.snapshot.userPresence[2], user)
        XCTAssertEqual(store.presence.snapshot.groupPresence["7"], group)
        await second.emit(
            .presenceSnapshot(
                .init(
                    requestId: secondID, users: [.init(uid: 2, online: false)],
                    groups: [.init(chatId: "7", memberCount: 8, onlineCount: 2)])))
        await eventually { store.presence.snapshot.userPresence[2]?.online == false }
        XCTAssertEqual(store.presence.snapshot.groupPresence["7"]?.onlineCount, 2)
        coordinator.setSceneActive(id: scene, active: true)
        await eventually { await second.latestWatch.map { $0.requestID > secondID } == true }
        let resumed = await second.latestWatch
        XCTAssertGreaterThan(try XCTUnwrap(resumed?.requestID), secondID)
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.online, false)
        XCTAssertEqual(store.presence.snapshot.groupPresence["7"]?.onlineCount, 2)
        await second.emit(
            .presenceSnapshot(
                .init(requestId: try XCTUnwrap(resumed?.requestID), users: [], groups: [])))
        await eventually {
            store.presence.snapshot.userPresence.isEmpty
                && store.presence.snapshot.groupPresence.isEmpty
        }
        coordinator.setSession(uid: nil)
        XCTAssertTrue(store.presenceScope.isEmpty)
        XCTAssertTrue(store.presence.snapshot.userPresence.isEmpty)
    }

    func testPresenceScopesDeduplicateAndRetainOtherConsumersWithinServerLimits() {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let first = UUID()
        let second = UUID()
        store.setPresenceScope(PresenceScope(userIDs: [2], chatIDs: ["7"]), for: first)
        store.setPresenceScope(PresenceScope(userIDs: [2, 3], chatIDs: ["7"]), for: second)
        store.removePresenceScope(for: first)
        XCTAssertEqual(store.presenceScope, PresenceScope(userIDs: [2, 3], chatIDs: ["7"]))
        store.setPresenceScope(
            PresenceScope(userIDs: Array(1...Int32(120)), chatIDs: ["1", "2", "3", "4", "5"]),
            for: second)
        XCTAssertEqual(store.presenceScope.userIDs, Array(1...Int32(100)))
        XCTAssertEqual(store.presenceScope.chatIDs, ["1", "2", "3", "4"])
        store.removePresenceScope(for: second)
        XCTAssertTrue(store.presenceScope.isEmpty)
    }

    func testInitialOpenWarnsOnlyAfterThreeForegroundFailures() async {
        let clock = RealtimeTestClock()
        let provider = RealtimeTestProvider(sockets: [], holdOpen: true)
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        XCTAssertEqual(store.state.realtimeStatus, .connecting)

        await eventually { await provider.opens == 1 }
        await provider.releaseOpen()
        await eventually { await clock.hasSleep(seconds: 1) }
        XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        await clock.advance(seconds: 1)
        await eventually { await provider.opens == 2 }
        await provider.releaseOpen()
        await eventually { await clock.hasSleep(seconds: 2) }
        XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        await clock.advance(seconds: 2)
        await eventually { await provider.opens == 3 }
        await provider.releaseOpen()
        await eventually { await clock.hasSleep(seconds: 4) }
        XCTAssertEqual(store.state.realtimeStatus, .unavailable)
        coordinator.setSession(uid: 2)
        XCTAssertEqual(store.state.realtimeStatus, .connecting)
        await eventually { await provider.opens == 4 }
        await provider.releaseOpen()
        await eventually { await clock.hasSleep(seconds: 1) }
        XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        coordinator.setSession(uid: nil)
        XCTAssertEqual(store.state.realtimeStatus, .idle)
    }

    func testSocketDropDoesNotConsumeAReconnectionFailure() async {
        let clock = RealtimeTestClock()
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket])
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        await eventually { await socket.frames == [.appState(.active)] }
        XCTAssertEqual(store.state.realtimeStatus, .connected)
        await socket.close()
        await eventually { await clock.hasSleep(seconds: 1) }
        XCTAssertEqual(store.state.realtimeStatus, .reconnecting)

        for (delay, nextDelay) in [(1.0, 2.0), (2.0, 4.0)] {
            await clock.advance(seconds: delay)
            await eventually { await clock.hasSleep(seconds: nextDelay) }
            XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        }
        await clock.advance(seconds: 4)
        await eventually { await clock.hasSleep(seconds: 8) }
        XCTAssertEqual(store.state.realtimeStatus, .unavailable)
        coordinator.setSession(uid: nil)
    }

    func testBackgroundFailuresDoNotConsumeForegroundWarningBudget() async {
        let clock = RealtimeTestClock()
        let provider = RealtimeTestProvider(sockets: [])
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSession(uid: 1)
        await eventually { await clock.hasSleep(seconds: 1) }
        for (delay, nextDelay) in [(1.0, 2.0), (2.0, 4.0), (4.0, 8.0)] {
            await clock.advance(seconds: delay)
            await eventually { await clock.hasSleep(seconds: nextDelay) }
            XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        }

        coordinator.setSceneActive(id: UUID(), active: true)
        XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        for (delay, nextDelay) in [(8.0, 16.0), (16.0, 30.0)] {
            await clock.advance(seconds: delay)
            await eventually { await clock.hasSleep(seconds: nextDelay) }
            XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        }
        await clock.advance(seconds: 30)
        await eventually { await provider.opens == 7 }
        await eventually { store.state.realtimeStatus == .unavailable }
        coordinator.setSession(uid: nil)
    }

    func testForegroundResumeClearsWarningWithoutResettingTransportBackoff() async {
        let clock = RealtimeTestClock()
        let provider = RealtimeTestProvider(sockets: [])
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.setSession(uid: 1)
        await eventually { await clock.hasSleep(seconds: 1) }
        await clock.advance(seconds: 1)
        await eventually { await clock.hasSleep(seconds: 2) }
        await clock.advance(seconds: 2)
        await eventually { await clock.hasSleep(seconds: 4) }
        XCTAssertEqual(store.state.realtimeStatus, .unavailable)
        coordinator.setSceneActive(id: scene, active: false)
        coordinator.setSceneActive(id: scene, active: true)
        XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        let opens = await provider.opens
        XCTAssertEqual(opens, 3)
        for (delay, nextDelay) in [(4.0, 8.0), (8.0, 16.0)] {
            await clock.advance(seconds: delay)
            await eventually { await clock.hasSleep(seconds: nextDelay) }
            XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        }
        await clock.advance(seconds: 16)
        await eventually { await clock.hasSleep(seconds: 30) }
        XCTAssertEqual(store.state.realtimeStatus, .unavailable)
        coordinator.setSession(uid: nil)
    }

    func testRestoredPathInterruptsBackoffButDoesNotReplaceAHealthySocket() async {
        let clock = RealtimeTestClock()
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(results: [.failure(.unavailable), .success(socket)])
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSession(uid: 1)
        await eventually { await clock.hasSleep(seconds: 1) }
        coordinator.setNetworkOpportunity(false, restored: false)
        coordinator.setNetworkOpportunity(true, restored: true)
        await eventually { await socket.frames == [.appState(.inactive)] }
        XCTAssertEqual(store.state.realtimeStatus, .connected)

        coordinator.setNetworkOpportunity(false, restored: false)
        coordinator.setNetworkOpportunity(true, restored: true)
        await eventually { await clock.hasSleep(seconds: 10) }
        await clock.advance(seconds: 10)
        await eventually { await socket.frames.contains(.ping(.inactive)) }
        let opens = await provider.opens
        XCTAssertEqual(opens, 2)
        coordinator.setSession(uid: nil)
    }

    func testSuccessfulOpenImmediatelyClearsWarningAndResetsOpenFailureBudget() async {
        let clock = RealtimeTestClock()
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(
            results: [
                .failure(.unavailable), .failure(.unavailable), .failure(.unavailable),
                .success(socket),
            ])
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        await eventually { await clock.hasSleep(seconds: 1) }
        await clock.advance(seconds: 1)
        await eventually { await clock.hasSleep(seconds: 2) }
        await clock.advance(seconds: 2)
        await eventually { await clock.hasSleep(seconds: 4) }
        XCTAssertEqual(store.state.realtimeStatus, .unavailable)
        await clock.advance(seconds: 4)
        await eventually { await socket.frames == [.appState(.active)] }
        XCTAssertEqual(store.state.realtimeStatus, .connected)
        await socket.close()
        await eventually { await clock.hasSleep(seconds: 8) }
        XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        for (delay, nextDelay) in [(8.0, 16.0), (16.0, 30.0)] {
            await clock.advance(seconds: delay)
            await eventually { await clock.hasSleep(seconds: nextDelay) }
            XCTAssertEqual(store.state.realtimeStatus, .reconnecting)
        }
        await clock.advance(seconds: 30)
        await eventually { await provider.opens == 7 }
        await eventually { store.state.realtimeStatus == .unavailable }
        coordinator.setSession(uid: nil)
    }

    func testShortLivedReconnectsEventuallyWarn() async {
        let clock = RealtimeTestClock()
        let sockets = (0..<4).map { _ in RealtimeTestSocket() }
        let provider = RealtimeTestProvider(sockets: sockets)
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        await eventually { await sockets[0].frames == [.appState(.active)] }
        await sockets[0].close()
        await eventually { await clock.hasSleep(seconds: 1) }
        for (index, delay, nextDelay) in [(1, 1.0, 2.0), (2, 2.0, 4.0), (3, 4.0, 8.0)] {
            await clock.advance(seconds: delay)
            await eventually { await sockets[index].frames == [.appState(.active)] }
            XCTAssertEqual(store.state.realtimeStatus, .connected)
            await sockets[index].close()
            await eventually { await clock.hasSleep(seconds: nextDelay) }
            XCTAssertEqual(store.state.realtimeStatus, index == 3 ? .unavailable : .reconnecting)
        }
        coordinator.setSession(uid: nil)
    }

    func testStatusSeedsAndSynchronouslyUpdatesRegisteredTimelineModels() async {
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let model = ConversationTimelineModel(
            chatID: "1", currentUserID: 1, isGroupChat: true, source: store,
            messageStore: store.conversationMessages)
        store.setRealtimeStatus(.reconnecting)
        store.registerTimeline(model)
        XCTAssertEqual(model.state.realtimeStatus, .reconnecting)
        store.setRealtimeStatus(.unavailable)
        XCTAssertEqual(model.state.realtimeStatus, .unavailable)
        await model.open()
        XCTAssertEqual(model.state.realtimeStatus, .unavailable)
        XCTAssertEqual(model.state.content, .initialLoadFailed)
        store.reset()
        XCTAssertEqual(store.state.realtimeStatus, .idle)
        XCTAssertEqual(model.state.realtimeStatus, .idle)
        store.unregisterTimeline(model)
        store.setRealtimeStatus(.connected)
        XCTAssertEqual(model.state.realtimeStatus, .idle)
        model.close()
    }

    func testReplacementSessionDiscardsLateOpeningSuccess() async {
        let first = RealtimeTestSocket()
        let second = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [first, second], holdOpen: true)
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {})
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        await eventually { await provider.opens == 1 }
        coordinator.setSession(uid: 2)
        XCTAssertEqual(store.state.realtimeStatus, .connecting)
        await eventually { await provider.opens == 2 }
        await provider.releaseOpen()
        await eventually { await first.closed }
        XCTAssertEqual(store.state.realtimeStatus, .connecting)
        await provider.releaseOpen()
        await eventually { await second.frames == [.appState(.active)] }
        XCTAssertEqual(store.state.realtimeStatus, .connected)
        coordinator.setSession(uid: nil)
        XCTAssertEqual(store.state.realtimeStatus, .idle)
    }

    func testReplacementSessionDiscardsLateInvalidTokenOpeningFailure() async {
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(
            results: [.failure(.invalidToken), .success(socket)], holdOpen: true)
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        var expirations = 0
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: { expirations += 1 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        await eventually { await provider.opens == 1 }
        coordinator.setSession(uid: 2)
        await eventually { await provider.opens == 2 }
        await provider.releaseOpen()
        await eventually { await provider.completedOpens == 1 }
        await provider.releaseOpen()
        await eventually { await socket.frames == [.appState(.active)] }
        XCTAssertEqual(expirations, 0)
        XCTAssertEqual(store.state.realtimeStatus, .connected)
        coordinator.setSession(uid: nil)
    }

    func testInvalidTokenOpeningFailureImmediatelyExpiresSession() async {
        let provider = RealtimeTestProvider(results: [.failure(.invalidToken)])
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        var expirations = 0
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: { expirations += 1 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        await eventually { expirations == 1 }
        XCTAssertEqual(store.state.realtimeStatus, .idle)
        let opens = await provider.opens
        XCTAssertEqual(opens, 1)
        coordinator.setSession(uid: nil)
    }

    func testExpirySuspendedInStorageCannotSignOutReplacementAccount() async {
        let storage = RealtimeExpiryStorage()
        let session = AuthSessionModel(
            apiClient: RealtimeTestHTTP(),
            credentialLoginClient: PrototypeCredentialLoginClient(),
            tokenStorage: storage
        )
        await session.signIn(candidateJWT: "1")
        let expiry = Task { await session.sessionDidExpire() }
        await eventually { await storage.isDeleting }
        let replacement = Task { await session.signIn(candidateJWT: "2") }
        await storage.releaseDelete()
        await expiry.value
        await replacement.value
        guard case .authenticated(let me) = session.state else {
            XCTFail("Old expiry signed out replacement account")
            return
        }
        XCTAssertEqual(me.uid, 2)
    }

    func testLogoutCannotPurgeWhileSessionExpirationIsInProgress() async {
        let storage = RealtimeExpiryStorage()
        let session = AuthSessionModel(
            apiClient: RealtimeTestHTTP(),
            credentialLoginClient: PrototypeCredentialLoginClient(),
            tokenStorage: storage)
        await session.signIn(candidateJWT: "1")
        var purged = false
        session.prepareForSignOut = {
            purged = true
            throw APIError.unavailable  // Do not start a second deletion on regression.
        }
        let expiry = Task { await session.sessionDidExpire() }
        await eventually { await storage.isDeleting }
        await session.logout()
        await storage.releaseDelete()
        await expiry.value
        XCTAssertFalse(purged)
        guard case .signedOut(.invalidOrRevoked) = session.state else {
            return XCTFail("Only the expiration should complete")
        }
    }

    func testSceneTransitionsKeepSocketAndHeartbeatsPublishCurrentPresence() async {
        let clock = RealtimeTestClock()
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket])
        let store = ChatStore(
            apiClient: RealtimeTestHTTP(),
            outgoingQueue: testOutgoingQueue(apiClient: RealtimeTestHTTP()), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        let first = UUID()
        let second = UUID()
        coordinator.setSceneActive(id: first, active: true)
        coordinator.setSceneActive(id: second, active: true)
        coordinator.setSession(uid: 1)
        await eventually { await socket.frames == [.appState(.active)] }
        coordinator.removeScene(id: first)
        coordinator.removeScene(id: second)
        await eventually { await socket.frames == [.appState(.active), .appState(.inactive)] }
        await eventually { await clock.hasSleep(seconds: 10) }
        await clock.advance(seconds: 10)
        await eventually { await socket.frames.last == .ping(.inactive) }
        await eventually { await clock.sleepCount(seconds: 10) == 2 }
        await socket.emit(.pong)
        await eventually { await clock.sleepCount(seconds: 10) == 1 }
        coordinator.setSceneActive(id: first, active: true)
        await eventually { await socket.frames.last == .appState(.active) }
        await clock.advance(seconds: 10)
        await eventually { await socket.frames.last == .ping(.active) }
        let frames = await socket.frames
        XCTAssertEqual(
            frames,
            [
                .appState(.active), .appState(.inactive), .ping(.inactive),
                .appState(.active), .ping(.active),
            ])
        let closed = await socket.closed
        let opens = await provider.opens
        XCTAssertFalse(closed)
        XCTAssertEqual(opens, 1)
        coordinator.setSession(uid: nil)
        await eventually { await socket.closed }
    }

    func testForegroundIdleRetainsWatchesAndOrdersPresenceAndHeartbeatsWithoutReconnect()
        async throws
    {
        let clock = RealtimeTestClock()
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket])
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        store.setPresenceScope(PresenceScope(userIDs: [2]), for: UUID())
        await socket.emit(.pong)
        await eventually { !coordinator.needsRecovery && store.state.realtimeStatus == .connected }
        await eventually { await socket.latestWatch?.userIDs == [2] }
        await eventually { await socket.unreadWatches.last?.appBadge == true }
        let presenceWatch = await socket.latestWatch
        let presenceID = try XCTUnwrap(presenceWatch?.requestID)
        let unreadWatch = await socket.unreadWatches.last
        let unreadID = try XCTUnwrap(unreadWatch?.requestID)
        let initialFrames = await socket.frames
        let initialUnreadCount = await socket.unreadWatches.count
        let initialRequests = await api.chatRequestCount

        coordinator.setUserActive(false)
        coordinator.setUserActive(false)
        await eventually { await socket.frames == initialFrames + [.appState(.inactive)] }
        await socket.emit(
            .presenceSnapshot(
                PresenceSnapshotPayload(
                    requestId: presenceID, users: [UserPresenceResponse(uid: 2, online: true)],
                    groups: [])))
        await eventually { store.presence.snapshot.userPresence[2]?.online == true }
        await eventually { await clock.hasSleep(seconds: 10) }
        await clock.advance(seconds: 10)
        await eventually { await socket.frames.last == .ping(.inactive) }
        await eventually { await clock.sleepCount(seconds: 10) == 2 }
        await socket.emit(.pong)
        await eventually { await clock.sleepCount(seconds: 10) == 1 }

        coordinator.setUserActive(true)
        await eventually { await socket.frames.last == .appState(.active) }
        // A suspended transport write must not let the following resume overtake idle.
        await socket.holdNextAppState()
        coordinator.setUserActive(false)
        await eventually { await socket.isHoldingAppState }
        coordinator.setUserActive(true)
        await socket.releaseAppState()
        let expectedFrames =
            initialFrames + [
                .appState(.inactive), .ping(.inactive), .appState(.active),
                .appState(.inactive), .appState(.active),
            ]
        await eventually { await socket.frames == expectedFrames }
        await socket.emit(
            .conversationUnread(
                .init(requestId: unreadID, full: true, summaries: [], appBadgeCount: 7)))
        await eventually { store.state.unreadBadgeCount() == 7 }
        let finalPresenceWatch = await socket.latestWatch
        let finalUnreadCount = await socket.unreadWatches.count
        let finalRequests = await api.chatRequestCount
        let opens = await provider.opens
        let closed = await socket.closed
        XCTAssertEqual(finalPresenceWatch?.requestID, presenceID)
        XCTAssertEqual(finalUnreadCount, initialUnreadCount)
        XCTAssertEqual(finalRequests, initialRequests)
        XCTAssertEqual(opens, 1)
        XCTAssertFalse(closed)
    }

    func testIdleDuringOpeningUsesInactiveInitialStateWithoutDeferringForegroundRecovery() async {
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket], holdOpen: true)
        let api = RealtimeTestHTTP()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {})
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        await eventually { await provider.opens == 1 }
        coordinator.setUserActive(false)
        await provider.releaseOpen()
        await eventually { await socket.frames == [.appState(.inactive)] }
        await eventually { await api.chatRequestStarted }
    }

    func testUserActivityWithoutForegroundSceneDoesNotAdvertiseActive() async {
        let clock = RealtimeTestClock()
        let socket = RealtimeTestSocket()
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]),
            store: ChatStore(
                apiClient: RealtimeTestHTTP(),
                outgoingQueue: testOutgoingQueue(apiClient: RealtimeTestHTTP()), onInvalidToken: {}),
            onInvalidToken: {}, sleep: { try await clock.sleep($0) }, jitter: { 0 })
        let scene = UUID()
        coordinator.setUserActive(false)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        await eventually { await socket.frames == [.appState(.inactive)] }
        // Foreground changes while idle must not redundantly advertise inactive.
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.removeScene(id: scene)
        coordinator.setUserActive(true)
        await eventually { await clock.hasSleep(seconds: 10) }
        await clock.advance(seconds: 10)
        await eventually { await socket.frames.last == .ping(.inactive) }
        let frames = await socket.frames
        XCTAssertEqual(frames, [.appState(.inactive), .ping(.inactive)])
    }

    func testAccountReplacementAndReconnectPreserveIdlePresenceWithForegroundScene() async {
        let clock = RealtimeTestClock()
        let first = RealtimeTestSocket()
        let replacement = RealtimeTestSocket()
        let reconnected = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [first, replacement, reconnected])
        let coordinator = RealtimeCoordinator(
            provider: provider,
            store: ChatStore(
                apiClient: RealtimeTestHTTP(),
                outgoingQueue: testOutgoingQueue(apiClient: RealtimeTestHTTP()), onInvalidToken: {}),
            onInvalidToken: {}, sleep: { try await clock.sleep($0) }, jitter: { 0 })
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        await eventually { await first.frames == [.appState(.active)] }
        coordinator.setUserActive(false)
        await eventually { await first.frames.last == .appState(.inactive) }
        coordinator.setSession(uid: 2)
        await eventually { await first.closed }
        await eventually { await replacement.frames == [.appState(.inactive)] }
        await replacement.close()
        await eventually { await clock.hasSleep(seconds: 1) }
        await clock.advance(seconds: 1)
        await eventually { await reconnected.frames == [.appState(.inactive)] }
        coordinator.setUserActive(true)
        await eventually {
            await reconnected.frames == [.appState(.inactive), .appState(.active)]
        }
        let opens = await provider.opens
        XCTAssertEqual(opens, 3)
    }

    func testMissingPongReconnectsWhileInactiveWithoutAdvertisingActive() async {
        let clock = RealtimeTestClock()
        let first = RealtimeTestSocket()
        let second = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [first, second])
        let coordinator = RealtimeCoordinator(
            provider: provider,
            store: ChatStore(
                apiClient: RealtimeTestHTTP(),
                outgoingQueue: testOutgoingQueue(apiClient: RealtimeTestHTTP()), onInvalidToken: {}),
            onInvalidToken: {}, sleep: { try await clock.sleep($0) }, jitter: { 0 }
        )
        coordinator.setSession(uid: 1)
        await eventually { await first.frames == [.appState(.inactive)] }
        await eventually { await clock.hasSleep(seconds: 10) }
        await clock.advance(seconds: 10)
        await eventually { await first.frames == [.appState(.inactive), .ping(.inactive)] }
        await eventually { await clock.sleepCount(seconds: 10) == 2 }
        await clock.advance(seconds: 10)
        await eventually { await first.closed }
        await eventually { await clock.hasSleep(seconds: 1) }
        await clock.advance(seconds: 1)
        await eventually { await second.frames == [.appState(.inactive)] }
        await eventually { await clock.hasSleep(seconds: 10) }
        await clock.advance(seconds: 10)
        await eventually { await second.frames == [.appState(.inactive), .ping(.inactive)] }
        let opens = await provider.opens
        XCTAssertEqual(opens, 2)
        coordinator.setSession(uid: nil)
    }

    func testSignOutDiscardsLateSocketOpening() async {
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket], holdOpen: true)
        var expired = false
        let coordinator = RealtimeCoordinator(
            provider: provider,
            store: ChatStore(
                apiClient: RealtimeTestHTTP(),
                outgoingQueue: testOutgoingQueue(apiClient: RealtimeTestHTTP()), onInvalidToken: {}),
            onInvalidToken: { expired = true }
        )
        coordinator.setSession(uid: 1)
        coordinator.setSceneActive(id: UUID(), active: true)
        await eventually { await provider.opens == 1 }
        coordinator.setSession(uid: nil)
        await provider.releaseOpen()
        await eventually { await socket.closed }
        XCTAssertFalse(expired)
    }

    func testFocusLossDuringOpeningUsesInactiveInitialState() async {
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket], holdOpen: true)
        let coordinator = RealtimeCoordinator(
            provider: provider,
            store: ChatStore(
                apiClient: RealtimeTestHTTP(),
                outgoingQueue: testOutgoingQueue(apiClient: RealtimeTestHTTP()), onInvalidToken: {}),
            onInvalidToken: {}
        )
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.setSession(uid: 1)
        await eventually { await provider.opens == 1 }
        coordinator.setSceneActive(id: scene, active: false)
        await provider.releaseOpen()
        await eventually { await socket.frames == [.appState(.inactive)] }
        let closed = await socket.closed
        XCTAssertFalse(closed)
        coordinator.setSession(uid: nil)
    }

    func testFocusRestoredDuringInactiveSendRetainsSocketAndFrameOrder() async {
        let socket = RealtimeTestSocket()
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]),
            store: ChatStore(
                apiClient: RealtimeTestHTTP(),
                outgoingQueue: testOutgoingQueue(apiClient: RealtimeTestHTTP()), onInvalidToken: {}),
            onInvalidToken: {}
        )
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.setSession(uid: 1)
        await eventually { await socket.frames == [.appState(.active)] }
        await socket.holdNextAppState()
        coordinator.setSceneActive(id: scene, active: false)
        await eventually { await socket.isHoldingAppState }
        coordinator.setSceneActive(id: scene, active: true)
        await socket.releaseAppState()
        await eventually {
            await socket.frames == [.appState(.active), .appState(.inactive), .appState(.active)]
        }
        let closed = await socket.closed
        XCTAssertFalse(closed)
        coordinator.setSession(uid: nil)
    }

    func testAccountReplacementClosesOnlyOldSocketAndPreservesScenePresence() async {
        let first = RealtimeTestSocket()
        let second = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [first, second])
        let coordinator = RealtimeCoordinator(
            provider: provider,
            store: ChatStore(
                apiClient: RealtimeTestHTTP(),
                outgoingQueue: testOutgoingQueue(apiClient: RealtimeTestHTTP()), onInvalidToken: {}),
            onInvalidToken: {}
        )
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.setSession(uid: 1)
        await eventually { await first.frames == [.appState(.active)] }
        coordinator.setSession(uid: 2)
        await eventually { await first.closed }
        await eventually { await second.frames == [.appState(.active)] }
        coordinator.setSceneActive(id: scene, active: false)
        await eventually { await second.frames == [.appState(.active), .appState(.inactive)] }
        let oldFrames = await first.frames
        let replacementClosed = await second.closed
        XCTAssertEqual(oldFrames, [.appState(.active)])
        XCTAssertFalse(replacementClosed)
        coordinator.setSession(uid: nil)
    }

    func testNativeListRecoveryStartsBeforeHelloAndJoinsConcurrentRefreshes() async throws {
        let api = RealtimeTestHTTP()
        await api.configureDifference(
            pages: [
                .init(
                    cursor: "baseline", complete: false, reset: "noBaseline",
                    chatSettings: .init(showMembershipMessages: true),
                    notificationSettings: .init(
                        muteGroupChatsByDefault: false, muteDirectChatsByDefault: false),
                    sharedRevision: 1, personalRevision: 1),
                .init(
                    cursor: "installed", complete: true,
                    chatSettings: .init(showMembershipMessages: true),
                    notificationSettings: .init(
                        muteGroupChatsByDefault: false, muteDirectChatsByDefault: false),
                    sharedRevision: 1, personalRevision: 1),
                .init(
                    cursor: "installed", complete: true,
                    chatSettings: .init(showMembershipMessages: true),
                    notificationSettings: .init(
                        muteGroupChatsByDefault: false, muteDirectChatsByDefault: false),
                    sharedRevision: 1, personalRevision: 1),
            ], holdFirst: true)
        let (store, _) = try makeSyncStore(api)
        let socket = RealtimeTestSocket()
        let reconnected = RealtimeTestSocket()
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket, reconnected]), store: store,
            onInvalidToken: {},
            sleep: { duration in
                if duration != .seconds(1) { try await Task.sleep(for: duration) }
            }, jitter: { 0 })
        defer { coordinator.setSession(uid: nil) }
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)

        // No hello or resumed frame is sent: list HTTP must be independently usable.
        try await Task.sleep(for: .milliseconds(350))
        await eventually { await api.hasHeldDifference }
        XCTAssertEqual(store.syncMode, .pending)
        XCTAssertFalse(store.syncResumed)
        let active = Task { await store.refreshActiveConversations() }
        let archived = Task { await store.refreshArchivedConversations() }
        for _ in 0..<20 { await Task.yield() }
        await api.releaseDifference()
        await active.value
        await archived.value
        await eventually { !coordinator.needsRecovery }
        let cursors = await api.differenceCursors
        let legacyCalls = await api.chatRequestCount
        XCTAssertEqual(cursors, [nil, "baseline"])
        XCTAssertEqual(legacyCalls, 0)
        XCTAssertEqual(store.state.chatListLoadPhase, .loaded)
        XCTAssertEqual(store.state.archivedChatListLoadPhase, .loaded)
        XCTAssertEqual(store.state.threadListLoadPhase, .loaded)
        XCTAssertEqual(store.state.archivedThreadListLoadPhase, .loaded)
        await socket.close()
        await eventually { await reconnected.frames.contains(.appState(.active)) }
        try await Task.sleep(for: .milliseconds(350))
        await eventually { !coordinator.needsRecovery }
        let reconnectCursors = await api.differenceCursors
        XCTAssertEqual(reconnectCursors, [nil, "baseline", "installed"])
        let legacyCallsAfterReconnect = await api.chatRequestCount
        XCTAssertEqual(legacyCallsAfterReconnect, 0)
    }

    func testNativeForegroundResumeRefreshesListBeforeReplayedPreviewsOnRetainedSocket()
        async throws
    {
        let api = RealtimeTestHTTP()
        let old = try TimelineTestFixtures.message(id: 10, chatID: "1", senderID: 2, at: 10)
        let head = try TimelineTestFixtures.message(id: 40, chatID: "1", senderID: 2, at: 40)
        let settings = ChatSettings(showMembershipMessages: true)
        let defaults = NotificationSettingsResponse(
            muteGroupChatsByDefault: false, muteDirectChatsByDefault: false)
        await api.configureDifference(pages: [
            .init(
                cursor: "baseline", complete: false, reset: "noBaseline",
                chatSettings: settings, notificationSettings: defaults,
                sharedRevision: 1, personalRevision: 1),
            .init(
                cursor: "installed", complete: true,
                chatSettings: settings, notificationSettings: defaults,
                sharedRevision: 1, personalRevision: 1,
                chats: [
                    nativeChatFixture(
                        .init(id: "1", unreadCount: 0, archived: false, kind: .group), latest: old)
                ]),
        ])
        let (store, cache) = try makeSyncStore(api)
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket])
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {})
        defer { coordinator.setSession(uid: nil) }
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.setSession(uid: 1)
        await eventually {
            store.state.chats.first?.lastMessage?.id == old.id && !coordinator.needsRecovery
        }
        try await cache.resetSyncChat(chatID: "1", cursor: "base", purge: false)
        await socket.emit(.messageSyncHello(1))
        await eventually {
            await socket.frames.contains(.resume([.init(chatID: "1", cursor: "base")], true, nil))
        }
        await socket.emit(.messageSyncReady(chatID: "1", cursor: "base"))
        await socket.emit(.messageSyncResumed)
        await eventually { store.syncResumed }
        coordinator.setSceneActive(id: scene, active: false)
        await api.configureDifference(
            pages: [
                .init(
                    cursor: "current", complete: true,
                    chatSettings: settings, notificationSettings: defaults,
                    sharedRevision: 2, personalRevision: 1,
                    chats: [
                        nativeChatFixture(
                            .init(id: "1", unreadCount: 0, archived: false, kind: .group),
                            latest: head)
                    ])
            ], holdFirst: true)
        coordinator.setSceneActive(id: scene, active: true)
        let replay = try TimelineTestFixtures.message(id: 20, chatID: "1", senderID: 2, at: 20)
        await socket.emit(
            .messageSyncBatch(
                .init(
                    chatID: "1", from: "base", to: "replayed",
                    changes: [.upsert(message: replay, appeared: true)])))
        await eventually { await api.hasHeldDifference }
        await eventually {
            (try? await cache.syncManifest()) == [.init(chatID: "1", cursor: "replayed")]
        }
        XCTAssertEqual(store.state.chats.first?.lastMessage?.id, old.id)
        await api.releaseDifference()
        await eventually {
            store.state.chats.first?.lastMessage?.id == head.id && !coordinator.needsRecovery
        }
        let cursors = await api.differenceCursors
        XCTAssertEqual(cursors, [nil, "baseline", "installed"])
        let opens = await provider.opens
        XCTAssertEqual(opens, 1)
    }

    func testInactiveOpenDefersBulkRecoveryUntilActivationWithoutReconnecting() async {
        let api = RealtimeTestHTTP()
        let socket = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [socket])
        let coordinator = RealtimeCoordinator(
            provider: provider,
            store: ChatStore(
                apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {}
            ),
            onInvalidToken: {}
        )
        coordinator.setSession(uid: 1)
        await eventually { await socket.frames == [.appState(.inactive)] }
        await socket.emit(.pong)
        for _ in 0..<20 { await Task.yield() }
        let refreshedWhileInactive = await api.chatRequestStarted
        XCTAssertFalse(refreshedWhileInactive)
        coordinator.setSceneActive(id: UUID(), active: true)
        await eventually { await api.chatRequestStarted }
        let opens = await provider.opens
        XCTAssertEqual(opens, 1)
        coordinator.setSession(uid: nil)
    }

    func testRecoveryDoesNotBlockLaterEventDelivery() async throws {
        let api = RealtimeTestHTTP(holdChats: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let socket = RealtimeTestSocket()
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {})
        var received = false
        let observation = store.conversationMessages.changes.sink { change in
            if case .realtime(.threadUpdate(let payload)) = change {
                received = payload.replyCount == 9
            }
        }
        coordinator.setSession(uid: 1)
        coordinator.setSceneActive(id: UUID(), active: true)
        await socket.emit(.pong)
        await eventually { await api.chatRequestStarted }
        await socket.emit(.presenceUpdate(PresenceUpdatePayload(activeConnections: 1)))
        await socket.emit(.unknown(type: "futureEvent"))
        await socket.emit(
            .threadUpdate(
                ThreadUpdatePayload(
                    threadRootId: "100", chatId: "1", lastReplyAt: Date(), replyCount: 9)))
        await eventually { received }
        XCTAssertTrue(received)
        coordinator.setSession(uid: nil)
        await api.releaseChats()
        withExtendedLifetime(observation) {}
    }

    func testHealthyForegroundResumeRetainsListsAndReplacesUnreadWatch() async throws {
        let api = RealtimeTestHTTP()
        let socket = RealtimeTestSocket()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {})
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        await eventually {
            store.state.chatListLoadPhase == .loaded
                && store.state.archivedChatListLoadPhase == .loaded
                && store.state.threadListLoadPhase == .loaded
                && store.state.archivedThreadListLoadPhase == .loaded
        }
        // List snapshots publish before the recovery task joins its child requests.
        // A healthy resume starts only after that initial recovery has completed.
        await eventually { !coordinator.needsRecovery }
        await socket.emit(.pong)
        await eventually { await socket.unreadWatches.last?.appBadge == true }
        let initialWatch = await socket.unreadWatches.last
        let initial = try XCTUnwrap(initialWatch)
        let summary = ConversationUnreadSummary(
            key: "messages-with-threads-archived", unreadAttentionCount: 1,
            unreadConversationCount: 8, unreadMessageCount: 12,
            unreadUnmutedAttentionCount: 0, unreadUnmutedConversationCount: 0,
            unreadUnmutedMessageCount: 0)
        await socket.emit(
            .conversationUnread(
                .init(
                    requestId: initial.requestID, full: true, summaries: [summary],
                    appBadgeCount: 7)))
        await eventually { store.state.conversationUnreadSummaries == [summary] }
        XCTAssertEqual(
            ConversationTabBadges(
                summaries: store.state.conversationUnreadSummaries, archived: true
            ).archiveEntryLabel(for: .messages), "8")
        let requestsBefore = await api.chatRequestCount

        coordinator.setSceneActive(id: scene, active: false)
        await eventually { await socket.unreadWatches.last?.requestID != initial.requestID }
        let backgroundWatch = await socket.unreadWatches.last
        let backgroundID = try XCTUnwrap(backgroundWatch?.requestID)
        let background = try XCTUnwrap(backgroundWatch)
        XCTAssertEqual(background.views, ChatStore.unreadSummaryViews)
        #if os(iOS)
            XCTAssertFalse(background.appBadge)
        #endif
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(requestId: backgroundID, full: true, summaries: [summary], appBadgeCount: 6)),
            currentUserID: 1)
        XCTAssertEqual(store.state.conversationUnreadSummaries, [summary])
        XCTAssertEqual(store.state.appBadgeCount, 6)
        coordinator.setSceneActive(id: scene, active: true)
        await eventually { await socket.unreadWatches.last?.requestID != backgroundID }
        let resumedWatch = await socket.unreadWatches.last
        let resumed = try XCTUnwrap(resumedWatch)
        XCTAssertGreaterThan(resumed.requestID, initial.requestID)
        XCTAssertEqual(store.state.conversationUnreadSummaries, [summary])
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(requestId: backgroundID, full: true, summaries: [], appBadgeCount: 99)),
            currentUserID: 1)
        XCTAssertEqual(store.state.conversationUnreadSummaries, [summary])
        await socket.emit(
            .conversationUnread(
                .init(requestId: initial.requestID, full: true, summaries: [], appBadgeCount: 99)))
        await socket.emit(
            .conversationUnread(
                .init(requestId: resumed.requestID, full: true, summaries: [], appBadgeCount: 4)))
        await eventually { store.state.unreadBadgeCount() == 4 }
        XCTAssertTrue(
            store.state.conversationUnreadSummaries.isEmpty,
            "A valid foreground snapshot must remove omitted archive summaries.")
        let requestsAfter = await api.chatRequestCount
        XCTAssertEqual(requestsAfter, requestsBefore, "Healthy resume must not reload list pages.")
    }

    func testConnectedBackgroundIndicatorsStayLiveBeyondOneMinuteAndClearOnDisconnect()
        async throws
    {
        let api = RealtimeTestHTTP()
        let socket = RealtimeTestSocket()
        let clock = RealtimeTestClock()
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {},
            sleep: { try await clock.sleep($0) }, jitter: { 0 })
        let scene = UUID()
        coordinator.setSceneActive(id: scene, active: true)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        store.setPresenceScope(.init(userIDs: [2], chatIDs: ["7"]), for: UUID())
        await socket.emit(.pong)
        await eventually { await socket.latestWatch?.userIDs == [2] }
        await eventually { await socket.unreadWatches.last != nil }
        let presenceWatch = await socket.latestWatch
        let unreadWatch = await socket.unreadWatches.last
        let presenceID = try XCTUnwrap(presenceWatch?.requestID)
        let unreadID = try XCTUnwrap(unreadWatch?.requestID)
        await store.applyRealtimeEvent(
            .presenceSnapshot(
                .init(
                    requestId: presenceID, users: [.init(uid: 2, online: true)],
                    groups: [.init(chatId: "7", memberCount: 8, onlineCount: 3)])),
            currentUserID: 1)
        let summary = ConversationUnreadSummary(
            key: "messages-with-threads-archived", unreadAttentionCount: 0,
            unreadConversationCount: 8, unreadMessageCount: 12,
            unreadUnmutedAttentionCount: 0, unreadUnmutedConversationCount: 0,
            unreadUnmutedMessageCount: 0)
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(
                    requestId: unreadID, full: true, summaries: [summary], appBadgeCount: 7,
                    mainUnread: .init(
                        showUnreadMessageCount: false,
                        chats: [.init(chatId: "other", unreadCount: 1)]))),
            currentUserID: 1)
        coordinator.setSceneActive(id: scene, active: false)
        await eventually { await socket.unreadWatches.last?.requestID != unreadID }
        let backgroundWatch = await socket.unreadWatches.last
        let backgroundID = try XCTUnwrap(backgroundWatch?.requestID)
        // Keep the socket healthy for longer than the removed one-minute timeout.
        for _ in 0..<7 {
            await eventually { await clock.sleepCount(seconds: 10) == 1 }
            await clock.advance(seconds: 10)
            await eventually { await clock.sleepCount(seconds: 10) == 2 }
            await socket.emit(.pong)
            await eventually { await clock.sleepCount(seconds: 10) == 1 }
        }
        XCTAssertEqual(store.presence.snapshot.userPresence[2]?.online, true)
        XCTAssertEqual(store.presence.snapshot.groupPresence["7"]?.onlineCount, 3)
        XCTAssertEqual(store.state.conversationUnreadSummaries, [summary])
        await socket.emit(
            .conversationUnread(
                .init(
                    requestId: backgroundID, full: true, summaries: [summary], appBadgeCount: 7)))
        await eventually { store.state.appBadgeCount == 7 }
        await socket.emit(
            .conversationUnread(
                .init(
                    requestId: backgroundID, full: false,
                    summaries: [
                        .init(
                            key: summary.key, unreadAttentionCount: 0,
                            unreadConversationCount: 2, unreadMessageCount: 4,
                            unreadUnmutedAttentionCount: 0, unreadUnmutedConversationCount: 0,
                            unreadUnmutedMessageCount: 0)
                    ], appBadgeCount: 4)))
        await eventually { store.state.appBadgeCount == 4 }
        XCTAssertEqual(
            ConversationTabBadges(
                summaries: store.state.conversationUnreadSummaries, archived: true
            ).archiveEntryLabel(for: .messages), "2")
        await socket.emit(
            .presenceSnapshot(.init(requestId: presenceID, users: [], groups: [])))
        await eventually {
            store.presence.snapshot.userPresence.isEmpty
                && store.presence.snapshot.groupPresence.isEmpty
        }
        await socket.emit(
            .conversationUnread(
                .init(requestId: backgroundID, full: true, summaries: [], appBadgeCount: 0)))
        await eventually { store.state.conversationUnreadSummaries.isEmpty }
        await store.applyRealtimeEvent(
            .conversationUnread(
                .init(requestId: backgroundID, full: true, summaries: [summary], appBadgeCount: 7)),
            currentUserID: 1)
        await socket.close()
        await eventually { store.state.realtimeStatus != .connected }
        XCTAssertTrue(store.state.conversationUnreadSummaries.isEmpty)
        XCTAssertNil(store.state.mainUnread)
    }

    #if os(macOS)
        func testBackgroundBadgeWatchWorksWithoutAnyWindows() async throws {
            let api = RealtimeTestHTTP()
            let socket = RealtimeTestSocket()
            let store = ChatStore(
                apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {}
            )
            let coordinator = RealtimeCoordinator(
                provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {})
            coordinator.setSession(uid: 1)
            defer { coordinator.setSession(uid: nil) }
            await socket.emit(.pong)
            await eventually { await socket.unreadWatches.last?.appBadge == true }
            let latestWatch = await socket.unreadWatches.last
            let watch = try XCTUnwrap(latestWatch)
            XCTAssertEqual(watch.views, ChatStore.unreadSummaryViews)
            await socket.emit(
                .conversationUnread(
                    .init(requestId: watch.requestID, full: true, summaries: [], appBadgeCount: 7)))
            await eventually { store.state.appBadgeCount == 7 }
            await socket.emit(
                .conversationUnread(
                    .init(requestId: watch.requestID, full: false, summaries: [], appBadgeCount: 0))
            )
            await eventually { store.state.appBadgeCount == 0 }
        }

        func testClosingLastWindowKeepsUnreadSummariesAndBadgeUpdates() async throws {
            let api = RealtimeTestHTTP()
            let socket = RealtimeTestSocket()
            let provider = RealtimeTestProvider(sockets: [socket])
            let store = ChatStore(
                apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {}
            )
            let coordinator = RealtimeCoordinator(
                provider: provider, store: store, onInvalidToken: {})
            let scene = UUID()
            coordinator.setSceneActive(id: scene, active: true)
            coordinator.setSession(uid: 1)
            defer { coordinator.setSession(uid: nil) }
            await socket.emit(.pong)
            await eventually { await socket.unreadWatches.last?.appBadge == true }
            let initialWatch = await socket.unreadWatches.last
            let initial = try XCTUnwrap(initialWatch)
            coordinator.removeScene(id: scene)
            await eventually { await socket.unreadWatches.last?.requestID != initial.requestID }
            let backgroundWatch = await socket.unreadWatches.last
            let background = try XCTUnwrap(backgroundWatch)
            XCTAssertTrue(background.appBadge)
            XCTAssertEqual(background.views, ChatStore.unreadSummaryViews)
            await eventually { await socket.stateWatches.last?.conversations.isEmpty == true }
            await socket.emit(
                .conversationUnread(
                    .init(
                        requestId: background.requestID, full: true, summaries: [], appBadgeCount: 9
                    )))
            await eventually { store.state.appBadgeCount == 9 }
            let opens = await provider.opens
            let closed = await socket.closed
            XCTAssertEqual(opens, 1)
            XCTAssertFalse(closed)
        }
    #endif

    func testConversationScopeChangesSendWatchFramesWithoutPublishingSharedUI() async throws {
        let api = RealtimeTestHTTP()
        let first = RealtimeTestSocket()
        let second = RealtimeTestSocket()
        let provider = RealtimeTestProvider(sockets: [first, second], holdOpen: true)
        let store = ChatStore(
            apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {})
        let coordinator = RealtimeCoordinator(
            provider: provider, store: store, onInvalidToken: {})
        coordinator.setSceneActive(id: UUID(), active: true)
        coordinator.setSession(uid: 1)
        defer { coordinator.setSession(uid: nil) }
        await eventually { await provider.opens == 1 }
        let consumer = UUID()
        let initialScope = [ConversationRef(chatId: "chat")]
        store.setConversationStateScope(initialScope, for: consumer)
        await first.emit(.pong)
        await provider.releaseOpen()
        await eventually { await first.stateWatches.last?.conversations == initialScope }
        await eventually {
            store.state.chatListLoadPhase == .loaded
                && store.state.archivedChatListLoadPhase == .loaded
                && store.state.threadListLoadPhase == .loaded
                && store.state.archivedThreadListLoadPhase == .loaded
        }
        let initialFrame = await first.stateWatches.last
        let initial = try XCTUnwrap(initialFrame)
        var sharedUIChanged = false
        let observation = store.objectWillChange.sink { sharedUIChanged = true }
        defer { observation.cancel() }
        let replacementScope = [ConversationRef(chatId: "chat", threadId: MessageID(42))]
        store.setConversationStateScope(replacementScope, for: consumer)
        XCTAssertFalse(sharedUIChanged)
        await eventually { await first.stateWatches.last?.conversations == replacementScope }
        let replacementFrame = await first.stateWatches.last
        let replacement = try XCTUnwrap(replacementFrame)
        XCTAssertGreaterThan(replacement.requestID, initial.requestID)
        store.removeConversationStateScope(for: consumer)
        XCTAssertFalse(sharedUIChanged)
        await eventually { await first.stateWatches.last?.conversations == [] }

        observation.cancel()
        store.setConversationStateScope(initialScope, for: consumer)
        await eventually { await first.stateWatches.last?.conversations == initialScope }
        coordinator.setSession(uid: 2)
        await eventually { await provider.opens == 2 }
        await second.emit(.pong)
        await provider.releaseOpen()
        await eventually { await second.stateWatches.last?.conversations == [] }
        XCTAssertTrue(
            store.conversationStateScope.isEmpty, "Account replacement drops old consumers")
    }

    #if os(macOS)
        func testNativeWindowAttachmentDoesNotPublishInsideViewUpdate() async {
            let api = RealtimeTestHTTP()
            let socket = RealtimeTestSocket()
            let store = ChatStore(
                apiClient: api, outgoingQueue: testOutgoingQueue(apiClient: api), onInvalidToken: {}
            )
            let coordinator = RealtimeCoordinator(
                provider: RealtimeTestProvider(sockets: [socket]), store: store, onInvalidToken: {})
            let scene = UUID()
            coordinator.setSceneActive(id: scene, active: true)
            coordinator.setSession(uid: 1)
            defer {
                coordinator.macActivityMonitor.stop()
                coordinator.setSession(uid: nil)
            }
            await eventually { await socket.frames == [.appState(.active)] }
            await eventually { !coordinator.needsRecovery }
            var isUpdatingView = true
            var publishedDuringViewUpdate = false
            let observation = store.objectWillChange.sink {
                if isUpdatingView { publishedDuringViewUpdate = true }
            }
            defer { observation.cancel() }
            let window = NSWindow(
                contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            defer { window.close() }
            // Like make/update/dismantleNSView, attachment is synchronous in the
            // view transaction. An invisible native window removes scene eligibility.
            coordinator.macActivityMonitor.attach(window: window, id: scene)
            isUpdatingView = false
            await eventually { await socket.frames.last == .appState(.inactive) }
            XCTAssertFalse(
                publishedDuringViewUpdate,
                "Native lifecycle callbacks must not synchronously mutate SwiftUI-observed state.")
        }
    #endif

    private func eventually(
        _ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected asynchronous transition did not occur", file: file, line: line)
    }
}

private actor RealtimeTestClock {
    private struct Waiter {
        let deadline: Double
        let duration: Double
        let continuation: CheckedContinuation<Void, Error>
    }
    private var now = 0.0
    private var waiters: [UUID: Waiter] = [:]

    func sleep(_ duration: Duration) async throws {
        let components = duration.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = Waiter(
                    deadline: now + seconds, duration: seconds, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func hasSleep(seconds: Double) -> Bool { waiters.values.contains { $0.duration == seconds } }
    func sleepCount(seconds: Double) -> Int {
        waiters.values.filter { $0.duration == seconds }.count
    }
    func advance(seconds: Double) {
        now += seconds
        let due = waiters.filter { $0.value.deadline <= now }
        for (id, waiter) in due {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }
    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }
}

actor RealtimeTestSocket: RealtimeConnection {
    enum Frame: Equatable, Sendable {
        case appState(RealtimeAppState)
        case ping(RealtimeAppState)
        case watch(UInt64, [Int32], [String])
        case resume([MessageSyncCheckpoint], Bool, String?, String? = nil)
        case discovery(UInt64, String, Bool)
        case syncPage(UInt64, String, ListMessagesQuery)
    }
    struct UnreadWatch: Sendable {
        let requestID: UInt32
        let views: [ConversationView]
        let appBadge: Bool
    }
    struct StateWatch: Sendable {
        let requestID: UInt32
        let conversations: [ConversationRef]
    }
    private(set) var unreadWatches: [UnreadWatch] = []
    private(set) var stateWatches: [StateWatch] = []
    private(set) var frames: [Frame] = []
    struct Watch: Sendable {
        let requestID: UInt64
        let userIDs: [Int32]
        let chatIDs: [String]
    }
    var latestWatch: Watch? {
        for case .watch(let id, let users, let groups) in frames.reversed() {
            return Watch(requestID: id, userIDs: users, chatIDs: groups)
        }
        return nil
    }
    private var events: [RealtimeServerEvent] = []
    private var receiver: CheckedContinuation<RealtimeServerEvent, Error>?
    private var holdsNextAppState = false
    private var heldAppState: CheckedContinuation<Void, Never>?
    var isHoldingAppState: Bool { heldAppState != nil }
    func holdNextAppState() { holdsNextAppState = true }
    func releaseAppState() {
        heldAppState?.resume()
        heldAppState = nil
    }
    private(set) var closed = false
    func receive() async throws -> RealtimeServerEvent {
        if closed { throw CancellationError() }
        if !events.isEmpty { return events.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    func sendPing(state: RealtimeAppState) async throws {
        guard !closed else { throw CancellationError() }
        frames.append(.ping(state))
    }
    func sendAppState(_ state: RealtimeAppState) async throws {
        if holdsNextAppState {
            holdsNextAppState = false
            await withCheckedContinuation { heldAppState = $0 }
        }
        guard !closed else { throw CancellationError() }
        frames.append(.appState(state))
    }
    func sendWatchPresence(requestID: UInt64, userIDs: [Int32], chatIDs: [String]) async throws {
        guard !closed else { throw CancellationError() }
        frames.append(.watch(requestID, userIDs, chatIDs))
    }
    func sendWatchConversationUnread(
        requestID: UInt32, views: [ConversationView], appBadge: Bool
    ) async throws {
        guard !closed else { throw CancellationError() }
        unreadWatches.append(.init(requestID: requestID, views: views, appBadge: appBadge))
    }
    func sendWatchConversationStates(
        requestID: UInt32, conversations: [ConversationRef]
    ) async throws {
        guard !closed else { throw CancellationError() }
        stateWatches.append(.init(requestID: requestID, conversations: conversations))
    }
    func sendMessageSyncResume(
        chats: [MessageSyncCheckpoint], last: Bool, priorityChatID: String?,
        threadDiscoveryChatID: String?
    ) async throws {
        guard !closed else { throw CancellationError() }
        frames.append(.resume(chats, last, priorityChatID, threadDiscoveryChatID))
    }
    func sendThreadDiscoverySnapshot(requestID: UInt64, chatID: String, stop: Bool) async throws {
        guard !closed else { throw CancellationError() }
        frames.append(.discovery(requestID, chatID, stop))
    }
    func sendMessageSyncPage(requestID: UInt64, chatID: String, query: ListMessagesQuery)
        async throws
    {
        guard !closed else { throw CancellationError() }
        frames.append(.syncPage(requestID, chatID, query))
    }
    func close() {
        closed = true
        releaseAppState()
        receiver?.resume(throwing: CancellationError())
        receiver = nil
    }
    func emit(_ event: RealtimeServerEvent) {
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: event)
        } else {
            events.append(event)
        }
    }
}

private actor RealtimeTestProvider: RealtimeConnectionProviding {
    private var results: [Result<RealtimeTestSocket, APIError>]
    private let holdOpen: Bool
    private var openings: [CheckedContinuation<Void, Never>] = []
    private(set) var opens = 0
    private(set) var completedOpens = 0
    private(set) var unreadCapabilities: [Int?] = []
    init(sockets: [RealtimeTestSocket], holdOpen: Bool = false) {
        results = sockets.map { .success($0) }
        self.holdOpen = holdOpen
    }
    init(results: [Result<RealtimeTestSocket, APIError>], holdOpen: Bool = false) {
        self.results = results
        self.holdOpen = holdOpen
    }
    func openRealtimeConnection(unreadSync: Int?) async throws -> any RealtimeConnection {
        unreadCapabilities.append(unreadSync)
        opens += 1
        let result = results.isEmpty ? .failure(APIError.unavailable) : results.removeFirst()
        if holdOpen { await withCheckedContinuation { openings.append($0) } }
        defer { completedOpens += 1 }
        return try result.get()
    }
    func releaseOpen() {
        guard !openings.isEmpty else { return }
        openings.removeFirst().resume()
    }
}

private actor RealtimeTestHTTP: ChahuaAPIClient, SessionAuthenticating {
    private let holdChats: Bool
    private var chats: [CheckedContinuation<Void, Never>] = []
    private(set) var chatRequestStarted = false
    private(set) var chatRequestCount = 0
    init(holdChats: Bool = false) { self.holdChats = holdChats }
    private var differencePages: [ConversationDifference]?
    private(set) var differenceCursors: [String?] = []
    private var holdFirstDifference = false
    private var heldDifference: CheckedContinuation<Void, Never>?
    var hasHeldDifference: Bool { heldDifference != nil }

    func configureDifference(pages: [ConversationDifference], holdFirst: Bool = false) {
        differencePages = pages
        holdFirstDifference = holdFirst
    }

    func releaseDifference() {
        heldDifference?.resume()
        heldDifference = nil
    }
    private var visibility: PresenceVisibility = .everyone
    private var presenceUpdateError: APIError?
    private(set) var presenceUpdateCount = 0
    private var holdsPresenceUpdate = false
    private var heldPresenceUpdate: CheckedContinuation<PresenceSettingsResponse, Error>?
    var hasHeldPresenceUpdate: Bool { heldPresenceUpdate != nil }
    private var receiptVisibility: ReadReceiptVisibility = .friends
    private var receiptOverrides: [Int32: FriendReadReceiptOverride] = [:]
    private(set) var receiptUpdateCount = 0
    private var receiptUpdateError: APIError?
    private var holdsReceiptUpdate = false
    private var heldReceiptUpdate: CheckedContinuation<ReadReceiptSettingsResponse, Error>?
    var hasHeldReceiptUpdate: Bool { heldReceiptUpdate != nil }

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
        ReadReceiptResponse()
    }
    func readReceiptSettings() async throws -> ReadReceiptSettingsResponse {
        .init(visibility: receiptVisibility)
    }
    func updateReadReceiptSettings(visibility: ReadReceiptVisibility) async throws
        -> ReadReceiptSettingsResponse
    {
        receiptUpdateCount += 1
        if let receiptUpdateError { throw receiptUpdateError }
        receiptVisibility = visibility
        if holdsReceiptUpdate {
            holdsReceiptUpdate = false
            return try await withCheckedThrowingContinuation { heldReceiptUpdate = $0 }
        }
        return .init(visibility: visibility)
    }
    func setReceiptUpdateError(_ error: APIError?) { receiptUpdateError = error }
    func holdNextReceiptUpdate() { holdsReceiptUpdate = true }
    func releaseReceiptUpdate() {
        heldReceiptUpdate?.resume(
            returning: ReadReceiptSettingsResponse(visibility: receiptVisibility))
        heldReceiptUpdate = nil
    }
    func friendReadReceiptSettings(peerUID: Int32) async throws -> FriendReadReceiptSettingsResponse
    {
        .init(override: receiptOverrides[peerUID] ?? .inherit)
    }
    func updateFriendReadReceiptSettings(peerUID: Int32, override: FriendReadReceiptOverride)
        async throws -> FriendReadReceiptSettingsResponse
    {
        receiptOverrides[peerUID] = override
        return .init(override: override)
    }

    func presenceSettings() async throws -> PresenceSettingsResponse {
        PresenceSettingsResponse(visibility: visibility)
    }

    func updatePresenceSettings(visibility: PresenceVisibility) async throws
        -> PresenceSettingsResponse
    {
        presenceUpdateCount += 1
        if let presenceUpdateError { throw presenceUpdateError }
        self.visibility = visibility
        if holdsPresenceUpdate {
            holdsPresenceUpdate = false
            return try await withCheckedThrowingContinuation { heldPresenceUpdate = $0 }
        }
        return PresenceSettingsResponse(visibility: visibility)
    }

    func setPresenceUpdateError(_ error: APIError?) { presenceUpdateError = error }
    func holdNextPresenceUpdate() { holdsPresenceUpdate = true }
    func releasePresenceUpdate() {
        heldPresenceUpdate?.resume(returning: PresenceSettingsResponse(visibility: visibility))
        heldPresenceUpdate = nil
    }

    func authenticate(candidateJWT: String) async throws -> MeResponse {
        try JSONDecoder().decode(
            MeResponse.self,
            from: Data(
                "{\"uid\":\(Int(candidateJWT) ?? 1),\"username\":\"Test\",\"gender\":0,\"stickerPackOrder\":[],\"permissions\":[]}"
                    .utf8
            ))
    }
    func createDevSession(uid: Int32, clientID: String) async throws -> String {
        throw APIError.unavailable
    }
    func me() async throws -> MeResponse { throw APIError.unavailable }
    func installStoredSession(
        _ token: String?, onRefresh: RefreshHandler?
    ) {}
    func authorizeStoredSession(expectedToken: String) throws {}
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
    func markChatRead(chatID: String, messageID: MessageID) async throws -> ReadStateResponse {
        throw APIError.unavailable
    }
    func markChatUnread(chatID: String) async throws -> ReadStateResponse {
        throw APIError.unavailable
    }
    func archiveChat(chatID: String) async throws { throw APIError.unavailable }
    func unarchiveChat(chatID: String) async throws { throw APIError.unavailable }
    func archiveThread(chatID: String, threadID: String) async throws { throw APIError.unavailable }
    func unarchiveThread(chatID: String, threadID: String) async throws {
        throw APIError.unavailable
    }
    func markThreadRead(chatID: String, threadID: String, messageID: MessageID) async throws
        -> ReadStateResponse
    { throw APIError.unavailable }
    func putReaction(chatID: String, messageID: MessageID, emoji: String) async throws {
        throw APIError.unavailable
    }
    func deleteReaction(chatID: String, messageID: MessageID, emoji: String) async throws {
        throw APIError.unavailable
    }
    func listThreads(query: ListThreadsQuery) async throws -> ListThreadsResponse {
        .init(threads: [])
    }
    func sendThreadMessage(chatID: String, threadID: String, body: CreateMessageBody) async throws
        -> MessageResponse
    { throw APIError.unavailable }
    func conversationDifference(cursor: String?) async throws -> ConversationDifference {
        differenceCursors.append(cursor)
        guard differencePages != nil else {
            throw APIError.http(status: 404, body: Data())
        }
        if holdFirstDifference {
            holdFirstDifference = false
            await withCheckedContinuation { heldDifference = $0 }
        }
        guard let page = differencePages?.first else { throw APIError.unavailable }
        differencePages?.removeFirst()
        return page
    }
    func getEntries(conversations: [ConversationRef]) async throws -> ConversationEntries {
        throw APIError.unavailable
    }
    private var unreadSnapshot: UnreadSnapshotResponse?
    func setUnreadSnapshot(_ snapshot: UnreadSnapshotResponse) { unreadSnapshot = snapshot }

    func getUnreadSnapshot(limit: Int?, after: ConversationRef?) async throws
        -> UnreadSnapshotResponse
    {
        guard let unreadSnapshot else { throw APIError.unavailable }
        return unreadSnapshot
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
        chatRequestStarted = true
        chatRequestCount += 1
        if holdChats { await withCheckedContinuation { chats.append($0) } }
        return ListChatsResponse(chats: [])
    }
    func releaseChats() {
        let pending = chats
        chats.removeAll()
        for request in pending { request.resume() }
    }
    func listMessages(chatID: String, query: ListMessagesQuery) async throws -> ListMessagesResponse
    { throw APIError.unavailable }
    func sendMessage(chatID: String, body: CreateMessageBody) async throws -> MessageResponse {
        throw APIError.unavailable
    }
}

private actor RealtimeExpiryStorage: SessionTokenStorage {
    private var deletion: CheckedContinuation<Void, Never>?
    var isDeleting: Bool { deletion != nil }
    func loadToken() async throws -> String? { nil }
    func saveToken(_ token: String) async throws {}
    func deleteToken() async throws { await withCheckedContinuation { deletion = $0 } }
    func loadOfflineBinding() -> OfflineSessionBinding? { nil }
    func saveOfflineBinding(_ binding: OfflineSessionBinding?) {}
    func releaseDelete() {
        deletion?.resume()
        deletion = nil
    }
}
