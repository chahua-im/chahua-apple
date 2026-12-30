import ChahuaAPI
import ChahuaMarkdown
import Combine
import Foundation
import os

@MainActor
enum ChatListLoadPhase: Equatable {
    case idle, loading, loaded, failed
}

enum ChatListAvailability: Equatable {
    case absent
    case cached(complete: Bool)
    case server(complete: Bool)

    var isComplete: Bool {
        switch self {
        case .absent: false
        case .cached(let complete), .server(let complete): complete
        }
    }
}

struct ChatState: Equatable {
    var realtimeStatus: RealtimeConnectionStatus = .idle
    var conversationUnreadSummaries: [ConversationUnreadSummary] = []
    var appBadgeCount: Int64?
    var mainUnread: MainUnreadSnapshot?
    var notificationDefaults: NotificationSettingsResponse?
    var listAvailability: [CachedListScope: ChatListAvailability] = [:]
    var savedListHasMore = Set<CachedListScope>()
    var savedListCursors: [CachedListScope: CachedListPage.Cursor] = [:]
    var savedListPagePhases: [CachedListScope: ChatListLoadPhase] = [:]
    var chats: [ChatListItem] = []
    var chatListLoadPhase: ChatListLoadPhase = .idle
    var chatListRefreshFailed = false
    var isRefreshingChats = false
    var threads: [ThreadListItem] = []
    var threadListLoadPhase: ChatListLoadPhase = .idle
    var threadListRefreshFailed = false
    var isRefreshingThreads = false
    var archivedChats: [ChatListItem] = []
    var archivedChatListLoadPhase: ChatListLoadPhase = .idle
    var archivedChatListRefreshFailed = false
    var isRefreshingArchivedChats = false
    var archivedThreads: [ThreadListItem] = []
    var archivedThreadListLoadPhase: ChatListLoadPhase = .idle
    var archivedThreadListRefreshFailed = false
    var isRefreshingArchivedThreads = false
}

extension ChatState {
    /// Uses the server's app-icon snapshot; a loaded-row total is only a fallback
    /// before the first authorized websocket publication.
    func unreadBadgeCount(now: Date = Date()) -> Int {
        if let appBadgeCount { return Int(max(0, min(Int64(UInt32.max), appBadgeCount))) }
        var total: Int64 = 0
        for chat in chats
        where !chat.archived && !chat.notificationMuted(defaults: notificationDefaults, now: now) {
            let count = max(0, min(Int64(UInt32.max), chat.unreadCount))
            total = min(Int64(UInt32.max), total + count)
        }
        return Int(total)
    }
}

enum MessageSyncStreamError: Error {
    case unexpectedFrame
    case checkpointMismatch
    case obsoleteAttempt
}

enum MessageSyncMode {
    case disconnected, pending, legacy, active
}

@MainActor
final class ChatStore: ObservableObject {
    private static let logger = Logger(subsystem: "app.chahua.chat", category: "conversations")
    @Published private(set) var state = ChatState()
    let presence = ChatPresenceStore()
    @Published private(set) var groupInfoByChatID: [String: GroupInfoResponse] = [:]
    @Published private(set) var memberSpeakingModesByChatID:
        [String: [Int32: MemberSpeakingModeResponse]] = [:]
    @Published private(set) var sessionRevision = 0
    let displayPreferences: ConversationDisplayPreferences
    private var blockListRequest: UUID?
    private var pendingBlockChanges: [Int32: Bool] = [:]
    @Published private(set) var blockListRefreshFailed = false
    @Published private(set) var messageUpdateError: String?
    private var groupInfoRevisions: [String: Int] = [:]
    private var groupInfoInvalidations = Set<String>()
    private var groupInfoReadSequences: [String: Int] = [:]
    private var groupSpeakingRevisions: [String: Int] = [:]
    private var memberSpeakingRevisions: [String: [Int32: Int]] = [:]
    private var groupRoleRevisions: [String: Int] = [:]
    let groupMemberChanges = PassthroughSubject<GroupMemberChange, Never>()
    private var fullSnapshotRecoveries = Set<String>()
    private var confirmedThreadRoots = Set<ConversationKey>()
    private var membershipPolicies: [String: MembershipMessagePolicy] = [:]
    private var membershipPolicyRevisions: [String: Int] = [:]
    private var membershipSettingsRevision = 0
    private var membershipSettingsWrites = 0
    private var membershipChatSettings: ChatSettings?
    // Viewport consumers change the transport watch, not visible UI state.
    // Publishing these through ObservableObject invalidates the list that owns
    // the consumers, reconfiguring every hosted row as avatars mount/unmount.
    private(set) var presenceScope = PresenceScope()
    let presenceScopeChanges = PassthroughSubject<Void, Never>()
    private var presenceConsumers: [UUID: PresenceScope] = [:]
    private var presenceRequestID: UInt64?
    static let unreadSummaryViews = ConversationTabBadges.unreadViews
    private static let unreadSummaryKeys = Set(unreadSummaryViews.map(\.key))
    private var unreadSyncConfirmedForAccount = false
    private lazy var unreadSync = AccountUnreadStore(
        snapshot: { [weak self] after in
            guard let self else { throw CancellationError() }
            return try await self.performGroupRequest(generation: self.generation) {
                try await self.apiClient.getUnreadSnapshot(limit: nil, after: after)
            }
        },
        selection: { [weak self] conversations in
            guard let self else { throw CancellationError() }
            return try await self.performGroupRequest(generation: self.generation) {
                try await self.apiClient.getUnreadStates(conversations: conversations)
            }
        },
        publishStates: { [weak self] mutations in self?.acceptSynchronizedUnread(mutations) },
        publishBadges: { [weak self] badges in self?.acceptSynchronizedBadges(badges) })

    var unreadSyncMode: AccountUnreadStore.Mode { unreadSync.mode }

    func beginUnreadSyncAttempt() { unreadSync.begin() }

    func endUnreadSyncAttempt() {
        let wasActive = unreadSync.mode == .active
        unreadSync.end()
        if wasActive {
            state.mainUnread = nil
            state.appBadgeCount = nil
            state.conversationUnreadSummaries = []
        }
    }

    func negotiateUnreadSync(active: Bool) {
        if active {
            clearConversationWatches()
            state.appBadgeCount = nil
            state.conversationUnreadSummaries = []
            unreadSyncConfirmedForAccount = true
        }
        unreadSync.negotiate(active: active, canRepair: syncMode != .active || syncResumed)
        if active { unreadSync.watch(conversationStateScope) } else { fallbackConversationStates() }
        pendingReadSweepRequested = true
        replayPendingReads()
    }

    func recoverUnreadSync() { unreadSync.refresh() }

    private func usingUnreadSync() async throws -> Bool {
        if unreadSync.mode == .disconnected, unreadSyncConfirmedForAccount {
            // Wait for another confirmed socket rather than replaying through a
            // deprecated endpoint during a gap in authoritative state delivery.
            throw APIError.unavailable
        }
        let requestGeneration = generation
        let connection = unreadSync.connectionRevision
        do {
            return try await unreadSync.confirmed()
        } catch is CancellationError
            where !Task.isCancelled && generation == requestGeneration
            && unreadSync.connectionRevision != connection
        {
            throw APIError.unavailable
        }
    }

    private func unreadScope(_ key: ConversationKey) -> ConversationRef {
        .init(chatId: key.chatID, threadId: key.threadID.flatMap(MessageID.init))
    }

    private func acceptSynchronizedBadges(_ badges: AccountUnreadStore.Badges) {
        guard
            state.appBadgeCount != badges.icon || state.mainUnread != badges.back
                || state.conversationUnreadSummaries != badges.summaries
        else { return }
        var snapshot = state
        snapshot.appBadgeCount = badges.icon
        snapshot.mainUnread = badges.back
        snapshot.conversationUnreadSummaries = badges.summaries
        state = snapshot
    }

    private func acceptSynchronizedUnread(_ mutations: [AccountUnreadStore.Mutation]) {
        for mutation in mutations {
            let scope = mutation.scope
            let key = ConversationKey(chatID: scope.chatId, threadID: scope.threadId?.description)
            if let value = mutation.state {
                if historyCache?.accessRevoked(key.chatID) == true { continue }
                deniedReadScopes.remove(key)
                let previous = confirmedReadCursors[key]
                if let previous, let cursor = value.lastReadMessageId, cursor > previous,
                    readAcknowledgements[key] == nil
                {
                    clearPendingRead(key, through: cursor)
                    onNotificationRead?(key, cursor)
                }
                if conversationReadStates[key] != nil || previous != nil || mutation.rewound
                    || conversationStateScope.contains(scope)
                {
                    applyReadState(
                        value.readState, chatID: key.chatID, threadID: key.threadID,
                        resetWatermark: mutation.rewound)
                }
            } else {
                guard deniedReadScopes.insert(key).inserted else { continue }
                if key.threadID == nil {
                    if historyCache?.accessRevoked(key.chatID) != true {
                        removeGroupFromLists(chatID: key.chatID)
                    }
                } else {
                    invalidatePendingRead(key)
                    confirmedReadCursors.removeValue(forKey: key)
                    state.threads.removeAll { $0.conversationKey == key }
                    state.archivedThreads.removeAll { $0.conversationKey == key }
                    removeCachedListRow(key)
                    applyReadState(
                        .init(lastReadMessageId: nil, unreadCount: 0),
                        chatID: key.chatID, threadID: key.threadID)
                    conversationReadStates.removeValue(forKey: key)
                }
            }
        }
    }
    /// Main-list eligibility and counting unit come from one authoritative snapshot,
    /// regardless of the route (including Archive) or independently delivered settings.
    func backBadgeCount(excludingChatID chatID: String?) -> Int {
        guard state.realtimeStatus == .connected, let chatID,
            let snapshot = state.mainUnread
        else { return 0 }
        var count: Int64 = 0
        for chat in snapshot.chats where chat.chatId != chatID {
            count += snapshot.showUnreadMessageCount ? max(0, min(1000, chat.unreadCount)) : 1
            if snapshot.showUnreadMessageCount && count >= 1000 { return 1000 }
        }
        return Int(count)
    }

    // Like presence, viewport/read-watch scope changes notify transport without
    // invalidating views observing the shared store.
    private(set) var conversationStateScope: [ConversationRef] = []
    let conversationStateScopeChanges = PassthroughSubject<Void, Never>()
    let conversationWatchInvalidations = PassthroughSubject<Void, Never>()
    private var conversationConsumers: [UUID: [ConversationRef]] = [:]
    private var unreadRequestID: UInt32?
    private var unreadFullRequestID: UInt32?
    private var statesRequestID: UInt32?
    private var statesFullRequestID: UInt32?
    private var watchedConversations = Set<ConversationKey>()
    private var readyConversations = Set<ConversationKey>()
    private var conversationReadStates: [ConversationKey: ReadStateResponse] = [:]
    private var localStateWrites: [ConversationKey: Int] = [:]
    private struct ReadAcknowledgement {
        let token: Int
        let requestedCursor: MessageID
        let resetVersion: Int
        let task: Task<Void, Error>
        var watchedThrough: MessageID?
        var sawWatchedState = false
    }
    private struct ReadFence {
        let cursor: MessageID
        let version: Int
        let watchRequestID: UInt32?
    }
    private var readAcknowledgements: [ConversationKey: ReadAcknowledgement] = [:]
    private var readFences: [ConversationKey: ReadFence] = [:]
    private var readStateVersion = 0
    private var readStateVersions: [ConversationKey: Int] = [:]
    private var readResetVersions: [ConversationKey: Int] = [:]
    private struct AutomaticRead {
        let target: MessageID
        let chatVersion: Int
        let version: Int
        let networkVersion: Int
    }
    private var confirmedReadCursors: [ConversationKey: MessageID] = [:]
    private var pendingReadVersions: [ConversationKey: Int] = [:]
    private var pendingReadChatVersions: [String: Int] = [:]
    private var deniedReadScopes = Set<ConversationKey>()
    private var readNetworkVersion = 0
    private var pendingReadTask: Task<Void, Never>?
    private var pendingReadSweepRequested = false
    private var pendingReadSweepVersion: Int?
    private var pendingReadWakes = Set<ConversationKey>()
    private var membershipStates: [ConversationKey: ThreadSubscriptionStatus] = [:]
    private var membershipRevision = 0
    private var rowRevisions: [ConversationKey: Int] = [:]
    private var rowTasks: [ConversationKey: Task<Void, Never>] = [:]
    private var nativeRowTask: Task<Void, Never>?
    private var dirtyRows = Set<ConversationKey>()
    private var stateFallbackTask: Task<Void, Never>?
    private var stateFallbackGeneration = 0
    private var fallbackKeys = Set<ConversationKey>()
    private var readFenceReconciliations = Set<ConversationKey>()
    private var groupChatWriteRevision = 0

    @Published var currentUserProfile: MeResponse? {
        didSet {
            let stickerAccountChanged = stickers.accountID != currentUserProfile?.uid
            stickers.setAccount(currentUserProfile?.uid)
            savedMessages.setAccount(currentUserProfile?.uid)
            friendRequestInbox.setAccount(currentUserProfile?.uid)
            if currentUserProfile?.uid != oldValue?.uid {
                resetInviteCards()
                resetProfileRequests()
                joinRequestInbox.setAccount(currentUserProfile?.uid)
            }
            if stickerAccountChanged
                || currentUserProfile?.stickerPackOrder != oldValue?.stickerPackOrder
            {
                stickers.setPackOrder(currentUserProfile?.stickerPackOrder ?? [])
            }
            guard currentUserProfile != oldValue else { return }
            if currentUserProfile?.uid != oldValue?.uid
                || currentUserProfile?.groupChatWriteRestricted
                    != oldValue?.groupChatWriteRestricted
            {
                groupChatWriteRevision &+= 1
                let chatIDs = Set(groupInfoByChatID.keys)
                    .union(savedSendDecisions.keys.map(\.chatID))
                for chatID in chatIDs
                where knownChatKind(chatID: chatID) == .group {
                    invalidateSendPermissions(chatID: chatID)
                }
                outgoingQueue.writePermissionsDidChange()
            }
            if let settings = membershipChatSettings, currentUserProfile != nil,
                currentUserProfile?.showMembershipMessages != settings.showMembershipMessages
                    || currentUserProfile?.showUnreadMessageCount != settings.showUnreadMessageCount
            {
                currentUserProfile = currentUserProfile?.withChatSettings(settings)
            } else if let show = currentUserProfile?.showMembershipMessages {
                acceptChatSettings(
                    .init(
                        showMembershipMessages: show,
                        showUnreadMessageCount: currentUserProfile?.showUnreadMessageCount ?? false)
                )
            }
            if state.notificationDefaults == nil, let profile = currentUserProfile,
                let groups = profile.muteGroupChatsByDefault,
                let direct = profile.muteDirectChatsByDefault
            {
                state.notificationDefaults = .init(
                    muteGroupChatsByDefault: groups, muteDirectChatsByDefault: direct)
                unreadSync.applyDefaults(state.notificationDefaults)
            }
            // Pending rows carry the sender captured in their projection.
            for key in outgoingQueue.snapshots.keys {
                conversationMessages.replacePending(
                    chatID: key.chatID, threadID: key.threadID,
                    with: pendingProjection(chatID: key.chatID, threadID: key.threadID))
            }
        }
    }
    @Published private(set) var pendingListActions = [ConversationKey: ConversationListAction]()
    @Published var listActionError: String?
    @Published private(set) var deletingMessageIDs = Set<MessageID>()
    let conversationMessages = ConversationMessageStore()
    let chatAccessInvalidations = PassthroughSubject<String, Never>()
    let outgoingQueue: OutgoingMessageQueue
    let historyCache: AccountHistoryCache?
    @Published var messageStorageFull = false
    @Published var isResettingLocalDatabase = false
    @Published var localDatabaseResetFailed = false
    var onResetLocalDatabase: ((Int32) async -> Void)?
    @Published private(set) var savedSendDecisions: [ConversationKey: Bool] = [:]
    private var sendPermissionVersions: [String: Int] = [:]
    private var sendPermissionPeers: [String: Int32] = [:]
    private var peerPermissionVersion = 0
    private var dispatchPermissionChecks = Set<ConversationKey>()
    private var reachabilityObservation: AnyCancellable?
    let listReadReceipts = ConversationListReadReceipts()
    @Published private(set) var pendingListPreviews: [ConversationKey: LocalOutgoingMessage] = [:]
    let reactions: MessageReactionController
    let pins: ChatPinController
    let drafts: ChatDraftStore
    let stickers: StickerLibrary
    let savedMessages: SavedMessageController
    private let managedGroupPreferences: (defaults: UserDefaults, namespace: String)?
    private var inviteCardTasks: [String: Task<GroupInviteCard, Error>] = [:]
    let inviteMembershipChanges = PassthroughSubject<String, Never>()
    lazy var joinRequestInbox = JoinRequestInbox(
        defaults: managedGroupPreferences?.defaults,
        namespace: managedGroupPreferences?.namespace ?? ""
    ) { [weak self] in
        guard let self else { throw CancellationError() }
        return try await self.performGroupRequest(generation: self.generation) {
            try await self.apiClient.pendingInviteChats()
        }
    }
    lazy var friendRequestInbox = FriendRequestInbox(
        listRequests: { [weak self] in
            guard let self, self.canFetchHistory else { throw APIError.unavailable }
            return try await self.listFriendRequests(archived: false)
        },
        decideRequest: { [weak self] id, decision in
            guard let self, self.canFetchHistory else { throw APIError.unavailable }
            try await self.decideFriendRequest(id: id, decision: decision)
        })
    var onNotificationRead: ((ConversationKey, MessageID) -> Void)?
    private var outgoingObservation: AnyCancellable?
    private var storageObservation: AnyCancellable?
    private var socialObservation: AnyCancellable?
    private var outgoingRevisions: [ConversationKey: Int64] = [:]

    private let apiClient: any ChahuaAPIClient
    private let onInvalidToken: @MainActor @Sendable () async -> Void
    private var generation = 0
    private var listStateRevision = 0
    private var accountListTask: Task<Void, Never>?
    private var accountListSerial = 0
    private var accountListDirty = false
    private var accountListIgnoresPath = false
    private var accountListRequestStarted = false
    private var accountListRequestedScopes = Set<ListKind>()
    private var listDifferenceSupported: Bool?
    private var listMutationRevision = 0
    private var listMutationWaiter: CheckedContinuation<Void, Never>?
    private var refreshTasks: [ListKind: (task: Task<Void, Never>, ignoresPath: Bool)] = [:]
    private var listHydrationTasks: [ListKind: Task<Void, Never>] = [:]
    private var savedListsRead = Set<ListKind>()
    private var refreshGeneration = 0
    private var invalidationTask: Task<Void, Never>?
    private var dirtyLists = Set<ListKind>()
    private var recoveryTasks: [String: Task<Void, Never>] = [:]
    private var recoveryDirty = Set<String>()
    private var recoveryGeneration = 0
    private var timelines: [ObjectIdentifier: WeakTimeline] = [:]
    private var timelineRegistration: UInt64 = 0
    private var activeThreadBrowser: String?
    let threadDiscovery = ThreadDiscovery()
    private(set) var syncMode: MessageSyncMode = .disconnected
    private(set) var syncResumed = false
    private(set) var syncCoveredChats = Set<String>()
    private var installedSyncCursors: [String: String] = [:]
    private var syncConnection: (attempt: Int, socket: any RealtimeConnection)?
    private enum SyncPreviewGate {
        case open, waitingForList, waitingForReplay
    }
    private var syncPreviewGate = SyncPreviewGate.open
    private var syncPreviewBatchAttempt: Int?
    private var deferredSyncPreviews: [ConversationKey: MessageResponse] = [:]
    private var syncWaiters: [UUID: CheckedContinuation<Bool, Error>] = [:]
    private struct PendingSyncPage {
        let chatID: String
        let continuation: CheckedContinuation<TimelinePage, Error>
        let send: Task<Void, Never>
    }
    private var pendingSyncPages: [UInt64: PendingSyncPage] = [:]
    private var nextSyncRequestID: UInt64 = 0
    private var foregroundActive = true
    private var groupMutationStates: [String: GroupMutationState] = [:]
    private var notificationRevision = 0
    private var notificationVersions: [String: Int] = [:]
    private var notificationSnapshots: [String: ChatNotificationSettingResponse] = [:]
    private var defaultsRevision = 0
    private var defaultsLoadTask: Task<Void, Error>?
    private var defaultsLoadRequested = false
    @Published private(set) var notificationDefaultsSaving = false
    let notificationPreferenceChanges = PassthroughSubject<Void, Never>()
    private var notificationExpiryTask: Task<Void, Never>?
    private var notificationExpiry: Date?

    func notificationChatSnapshot(_ chat: ChatListItem) -> ChatListItem {
        guard notificationVersions[chat.id] != nil, let snapshot = notificationSnapshots[chat.id]
        else { return chat }
        return chat.withNotificationState(
            mutedUntil: snapshot.mutedUntil, muteOverride: snapshot.muteOverride,
            isMuted: snapshot.isMuted, archived: chat.archived)
    }

    func trackNotificationExpiry(for chat: ChatListItem) {
        if notificationSnapshots[chat.id] == nil {
            notificationSnapshots[chat.id] = .init(
                chatId: chat.id, kind: chat.kind, archived: chat.archived,
                muteOverride: chat.muteOverride, mutedUntil: chat.mutedUntil,
                isMuted: chat.notificationMuted(defaults: state.notificationDefaults))
        }
        scheduleNotificationExpiry()
    }

    private func scheduleNotificationExpiry() {
        let now = Date()
        var next: Date?
        func consider(_ date: Date?) {
            guard let date, date > now else { return }
            if next == nil || date < next! { next = date }
        }
        for chat in state.chats { consider(chat.mutedUntil) }
        for chat in state.archivedChats { consider(chat.mutedUntil) }
        for snapshot in notificationSnapshots.values { consider(snapshot.mutedUntil) }
        guard next != notificationExpiry else { return }
        notificationExpiryTask?.cancel()
        notificationExpiry = next
        guard let next else {
            notificationExpiryTask = nil
            return
        }
        notificationExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(next.timeIntervalSinceNow)) } catch { return }
            guard let self else { return }
            self.notificationExpiry = nil
            self.objectWillChange.send()
            self.notificationPreferenceChanges.send()
            self.scheduleNotificationExpiry()
        }
    }

    private struct GroupMutationState {
        var token: UUID
        var waiters: [CheckedContinuation<UUID, Never>]
    }

    private func serializeGroupMutation<Result>(
        chatID: String, operation: @MainActor () async throws -> Result
    ) async throws -> Result {
        let token = await acquireGroupMutation(chatID: chatID)
        defer { releaseGroupMutation(chatID: chatID, token: token) }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquireGroupMutation(chatID: String) async -> UUID {
        if var state = groupMutationStates[chatID] {
            return await withCheckedContinuation { continuation in
                state.waiters.append(continuation)
                groupMutationStates[chatID] = state
            }
        }
        let token = UUID()
        groupMutationStates[chatID] = .init(token: token, waiters: [])
        return token
    }

    private func releaseGroupMutation(chatID: String, token: UUID) {
        guard var state = groupMutationStates[chatID], state.token == token else { return }
        defer { wakeListSyncAfterMutation() }
        guard !state.waiters.isEmpty else {
            groupMutationStates.removeValue(forKey: chatID)
            return
        }
        let next = state.waiters.removeFirst()
        let nextToken = UUID()
        state.token = nextToken
        groupMutationStates[chatID] = state
        next.resume(returning: nextToken)
    }

    private func cancelQueuedGroupMutations() {
        let waiters = groupMutationStates.values.flatMap { $0.waiters }
        groupMutationStates.removeAll()
        for waiter in waiters { waiter.resume(returning: UUID()) }
    }

    private func performGroupRequest<Result>(
        generation requestGeneration: Int, managedChatID: String? = nil,
        operation: () async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        guard generation == requestGeneration else { throw CancellationError() }
        let roleRevision = managedChatID.map { groupRoleRevisions[$0, default: 0] }
        do {
            let response = try await operation()
            try Task.checkCancellation()
            guard generation == requestGeneration else { throw CancellationError() }
            return response
        } catch {
            guard generation == requestGeneration else { throw CancellationError() }
            if let managedChatID, let roleRevision, let failure = error as? APIError {
                switch failure {
                case .http(status: 403, body: _), .invalidResponse(statusCode: 403):
                    denyGroupManagement(chatID: managedChatID, revision: roleRevision, role: nil)
                default: break
                }
            }
            if case APIError.invalidToken = error { await onInvalidToken() }
            acceptGroupChatWriteRejection(error)
            throw error
        }
    }

    private struct WeakTimeline {
        weak var value: ConversationTimelineModel?
        let registration: UInt64
    }

    private enum ListKind: CaseIterable, Hashable {
        case chats, threads, archivedChats, archivedThreads

        var archived: Bool { self == .archivedChats || self == .archivedThreads }

        var cacheScope: CachedListScope {
            switch self {
            case .chats: .activeChats
            case .threads: .activeThreads
            case .archivedChats: .archivedChats
            case .archivedThreads: .archivedThreads
            }
        }

        static func selected(chats: Bool, threads: Bool, archived: Bool) -> [Self] {
            var lists: [Self] = []
            if chats { lists.append(archived ? .archivedChats : .chats) }
            if threads { lists.append(archived ? .archivedThreads : .threads) }
            return lists
        }

        var phase: WritableKeyPath<ChatState, ChatListLoadPhase> {
            switch self {
            case .chats: \.chatListLoadPhase
            case .threads: \.threadListLoadPhase
            case .archivedChats: \.archivedChatListLoadPhase
            case .archivedThreads: \.archivedThreadListLoadPhase
            }
        }

        var refreshing: WritableKeyPath<ChatState, Bool> {
            switch self {
            case .chats: \.isRefreshingChats
            case .threads: \.isRefreshingThreads
            case .archivedChats: \.isRefreshingArchivedChats
            case .archivedThreads: \.isRefreshingArchivedThreads
            }
        }

        var refreshFailed: WritableKeyPath<ChatState, Bool> {
            switch self {
            case .chats: \.chatListRefreshFailed
            case .threads: \.threadListRefreshFailed
            case .archivedChats: \.archivedChatListRefreshFailed
            case .archivedThreads: \.archivedThreadListRefreshFailed
            }
        }
    }

    init(
        apiClient: any ChahuaAPIClient, outgoingQueue: OutgoingMessageQueue,
        displayPreferences: ConversationDisplayPreferences? = nil,
        historyCache: AccountHistoryCache? = nil,
        managedGroupPreferences: (defaults: UserDefaults, namespace: String)? = nil,
        onInvalidToken: @escaping @MainActor @Sendable () async -> Void
    ) {
        self.apiClient = apiClient
        self.managedGroupPreferences = managedGroupPreferences
        self.onInvalidToken = onInvalidToken
        self.outgoingQueue = outgoingQueue
        self.historyCache = historyCache
        self.displayPreferences =
            displayPreferences ?? ConversationDisplayPreferences(namespace: "injected")
        drafts = ChatDraftStore(outgoingQueue: outgoingQueue)
        reactions = MessageReactionController(
            apiClient: apiClient, messageStore: conversationMessages, onInvalidToken: onInvalidToken
        )
        pins = ChatPinController(apiClient: apiClient, onInvalidToken: onInvalidToken)
        stickers = StickerLibrary(apiClient: apiClient, onInvalidToken: onInvalidToken)
        savedMessages = SavedMessageController(apiClient: apiClient, onInvalidToken: onInvalidToken)
        outgoingObservation = outgoingQueue.events.sink { [weak self] event in
            self?.applyOutgoingEvent(event)
        }
        storageObservation = outgoingQueue.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        socialObservation = socialInvalidations.sink { [weak self] _ in
            self?.friendRequestInbox.invalidate()
        }
        outgoingQueue.isWriteRestricted = { [weak self] key in
            self?.groupChatWriteRestricted(chatID: key.chatID) == true
        }
        outgoingQueue.onWriteRejected = { [weak self] error in
            self?.acceptGroupChatWriteRejection(error)
        }
        reactions.isWriteRestricted = { [weak self] chatID in
            self?.groupChatWriteRestricted(chatID: chatID) == true
        }
        reactions.onWriteRejected = { [weak self] error in
            self?.acceptGroupChatWriteRejection(error)
        }
        outgoingQueue.authorizeWrite = { [weak self] chatID, threadID in
            guard let self else { throw SpeakingWriteError.unavailable }
            let key = ConversationKey(chatID: chatID, threadID: threadID)
            if self.historyCache != nil {
                try await self.authorizeDispatch(key)
            } else {
                try await self.requireSpeakingPermission(chatID: chatID, threadID: threadID)
            }
        }
        if historyCache != nil {
            outgoingQueue.authorizeEnqueue = { [weak self] key in
                guard let self else { throw CancellationError() }
                try await self.authorizeEnqueue(key)
            }
            reachabilityObservation = outgoingQueue.$online.removeDuplicates().sink {
                [weak self] online in
                self?.updateHistoryNetworkGate(pathUsable: online)
            }
        }
    }

    private func applyOutgoingEvent(_ event: OutgoingQueueEvent) {
        switch event {
        case .snapshot(let snapshot):
            guard installOutgoingSnapshot(snapshot) else { return }
            conversationMessages.replacePending(
                chatID: snapshot.chatID, threadID: snapshot.threadID,
                with: pendingProjection(chatID: snapshot.chatID, threadID: snapshot.threadID))
        case .delivered(let snapshot, let message, let published):
            // Published rows were cached atomically with settlement.
            _ = installOutgoingSnapshot(snapshot)
            if historyCache?.accessRevoked(message.chatId) == true {
                conversationMessages.replacePending(
                    chatID: snapshot.chatID, threadID: snapshot.threadID,
                    with: pendingProjection(chatID: snapshot.chatID, threadID: snapshot.threadID))
                return
            }
            let currentUserID = currentUserProfile?.uid ?? message.sender.uid
            applyMessageCreation(
                message.normalizedForRealtime(currentUserID: currentUserID),
                currentUserID: currentUserID,
                replacingPending: pendingProjection(
                    chatID: snapshot.chatID, threadID: snapshot.threadID),
                persistent: published)
        case .purged(let keys):
            for key in keys {
                conversationMessages.replacePending(
                    chatID: key.chatID, threadID: key.threadID, with: [])
            }
            drafts.discardAfterSignOutPurge()
            outgoingRevisions.removeAll()
            pendingListPreviews.removeAll()
        }
    }

    private func applyMessageCreation(
        _ message: MessageResponse, currentUserID: Int32,
        replacingPending pending: [PendingOutgoingMessage]? = nil, persistent: Bool = true
    ) {
        let message = deletedContentProjection(message) ?? message
        if message.isDeleted {
            discardDeletedReadTargets(chatID: message.chatId, ids: [message.id])
            drafts.redactReplyTargets([message.id], chatID: message.chatId)
        }
        if let pending {
            conversationMessages.replacePending(
                chatID: message.chatId, threadID: message.replyRootId,
                with: pending, acknowledging: message, persistent: persistent)
        } else {
            conversationMessages.apply(.message(message))
        }
        pins.applyRealtimeEvent(message.isDeleted ? .messageDeleted(message) : .message(message))
        let isOwnMembershipAnnouncement =
            message.replyRootId == nil
            && ((message.systemKind == .memberJoined && message.sender.uid == currentUserID)
                || (message.systemKind == .memberAdded
                    && message.systemLinks?.uid == currentUserID))
        if !isOwnMembershipAnnouncement { receivePreview(message, isNew: true) }
    }

    private func applyMessageUpdate(_ message: MessageResponse) {
        let message = deletedContentProjection(message) ?? message
        if message.replyRootId == nil, message.threadInfo == nil {
            confirmedThreadRoots.remove(
                .init(chatID: message.chatId, threadID: message.id.description))
        }
        if message.isDeleted {
            applyMessageDeletion(message)
            return
        }
        drafts.refreshReplyTarget(message)
        conversationMessages.apply(.messageUpdated(message))
        pins.applyRealtimeEvent(.messageUpdated(message))
        receivePreview(message, isNew: false)
        if unreadSync.mode != .active,
            !conversationStateReady(chatID: message.chatId, threadID: message.replyRootId)
        {
            reconcileRow(.init(chatID: message.chatId, threadID: message.replyRootId))
        }
        refreshVisibleActivity(
            chatID: message.chatId, threadID: message.replyRootId,
            mentions: true, reactions: false)
    }

    private func applyMessageDeletion(_ message: MessageResponse) {
        let redacted = message.redactedForDeletion()
        if message.replyRootId == nil, message.threadInfo == nil {
            confirmedThreadRoots.remove(
                .init(chatID: message.chatId, threadID: message.id.description))
        }
        discardDeletedReadTargets(chatID: message.chatId, ids: [message.id])
        drafts.redactReplyTargets([message.id], chatID: message.chatId)
        conversationMessages.apply(.messageDeleted(redacted))
        pins.applyRealtimeEvent(.messageDeleted(redacted))
        let root = message.replyRootId.flatMap(MessageID.init)
        applyDeletedPreviews(
            chatID: message.chatId, ids: [message.id], roots: root.map { [$0] } ?? [],
            includesMain: root == nil, complete: true)
    }

    private func deletedContentProjection(_ message: MessageResponse) -> MessageResponse? {
        let ids = conversationMessages.deletedMessageIDs(chatID: message.chatId)
        let redacted =
            message.isDeleted || ids.contains(message.id) ? message.redactedForDeletion() : nil
        if let reply = message.replyToMessage {
            if ids.contains(reply.id) {
                return (redacted ?? message).redactingReplyPreview(messageIDs: ids)
            }
            if reply.isDeleted {
                return (redacted ?? message).redactingReplyPreview(messageIDs: [reply.id])
            }
        }
        return redacted
    }

    private func redactingDeletedPreview(_ preview: MessagePreview, chatID: String)
        -> MessagePreview
    {
        let ids = conversationMessages.deletedMessageIDs(chatID: chatID)
        return preview.isDeleted || ids.contains(preview.id)
            ? preview.redactedForDeletion() : preview
    }

    private func installOutgoingSnapshot(_ snapshot: LocalConversationSnapshot) -> Bool {
        let key = ConversationKey(chatID: snapshot.chatID, threadID: snapshot.threadID)
        guard snapshot.revision >= outgoingRevisions[key, default: -1] else { return false }
        outgoingRevisions[key] = snapshot.revision
        drafts.install(snapshot)
        let preview = outgoingQueue.pendingMessages(chatID: key.chatID, threadID: key.threadID).last
        if pendingListPreviews[key] != preview { pendingListPreviews[key] = preview }
        return true
    }

    private func pendingProjection(chatID: String, threadID: String?) -> [PendingOutgoingMessage] {
        outgoingQueue.pendingMessages(chatID: chatID, threadID: threadID).map { message in
            PendingOutgoingMessage(
                chatID: message.chatID, threadID: message.threadID,
                clientGeneratedID: message.clientGeneratedID,
                body: .init(
                    messageType: message.messageType,
                    clientGeneratedId: message.clientGeneratedID,
                    message: message.messageType == .text ? message.text : nil,
                    replyToId: message.replyToMessage?.id, stickerId: message.sticker?.id),
                enqueuedAt: message.enqueuedAt, senderID: message.senderID,
                sender: currentUserProfile.flatMap {
                    $0.uid == message.senderID ? $0.asSender : nil
                },
                phase: outgoingQueue.phase(of: message),
                replyToMessage: message.replyToMessage.map {
                    redactingDeletedPreview($0, chatID: message.chatID)
                },
                attachments: message.attachments, sticker: message.sticker,
                forwardRequest: message.forwardRequest,
                localEveryoneMention: message.messageType == .text
                    && canMentionEveryone(chatID: chatID, threadID: threadID)
                    && !EveryoneMention.ranges(in: message.text).isEmpty
            )
        }
    }

    func retryLocalStorage() async {
        let requestGeneration = generation
        await outgoingQueue.retryStorage()
        guard generation == requestGeneration else { return }
        await drafts.flushAll()
    }

    func setForegroundActive(_ active: Bool) {
        if active != foregroundActive {
            AppDiagnostics.shared.record(.app, "foreground active=\(active)")
        }
        if active, !foregroundActive, syncMode == .active {
            syncPreviewGate = .waitingForList
        }
        foregroundActive = active
        outgoingQueue.requestForegroundActive(active)
        if active { recoverUnreadSync() }
        if !active {
            drafts.scheduleBackgroundFlush()
            stateFallbackTask?.cancel()
            stateFallbackGeneration += 1
            stateFallbackTask = nil
            fallbackKeys.removeAll()
        }
    }

    @Published private(set) var networkAuthorized = true
    @Published private(set) var canFetchHistory = true
    var onRetrySessionValidation: (() -> Void)?

    func canRetryHistory() -> Bool {
        if !networkAuthorized { onRetrySessionValidation?() }
        return networkAuthorized
    }

    func setNetworkAuthorized(_ authorized: Bool) {
        guard networkAuthorized != authorized else { return }
        networkAuthorized = authorized
        outgoingQueue.setDispatchAuthorized(authorized)
        if !authorized {
            cancelAccountListSync()
            cancelRowRepairs()
            refreshGeneration += 1
            for refresh in refreshTasks.values { refresh.task.cancel() }
            refreshTasks.removeAll()
        }
        updateHistoryNetworkGate(pathUsable: historyCache == nil || outgoingQueue.online)
    }

    private func updateHistoryNetworkGate(pathUsable: Bool) {
        let allowed = networkAuthorized && pathUsable
        guard canFetchHistory != allowed else { return }
        canFetchHistory = allowed
        if allowed { refreshBlockedGroupUsers() }
        readNetworkVersion += 1
        if !allowed {
            dispatchPermissionChecks.removeAll()
            for model in visibleTimelines() { model.historyPathChanged() }
        }
        if allowed, historyCache?.isAvailable == true, foregroundActive {
            let requestGeneration = generation
            Task { [weak self] in
                guard let self, generation == requestGeneration, networkAuthorized else { return }
                async let lists: Void = requestAccountListSync(signal: true)
                async let timelines: Void = resumeVisibleHistory()
                _ = await (lists, timelines)
            }
        }
    }

    func loadActiveChats() async { await loadList(.chats) }
    func loadActiveThreads() async { await loadList(.threads) }
    func loadArchivedChats() async { await loadList(.archivedChats) }
    func loadArchivedThreads() async { await loadList(.archivedThreads) }

    func refreshActiveChats() async { await refreshList(.chats) }
    func refreshActiveThreads() async { await refreshList(.threads) }

    func retryConversations(chats: Bool, threads: Bool, archived: Bool) async {
        guard canRetryHistory() else { return }
        await requestAccountListSync(
            ignoringPath: true,
            lists: ListKind.selected(chats: chats, threads: threads, archived: archived))
    }

    func refreshConversations(chats: Bool, threads: Bool, archived: Bool) async {
        guard canRetryHistory() else { return }
        unreadSync.refresh(replacing: true)
        await requestAccountListSync(
            ignoringPath: true,
            lists: ListKind.selected(chats: chats, threads: threads, archived: archived))
    }

    func refreshConversationListsAfterReconnect() async {
        stickers.recoverAfterReconnect()
        refreshBlockedGroupUsers()
        if listDifferenceSupported == false { listDifferenceSupported = nil }
        await requestAccountListSync(signal: true)
    }

    func refreshArchivedChats() async { await refreshList(.archivedChats) }
    func refreshArchivedThreads() async { await refreshList(.archivedThreads) }

    func loadMoreSavedConversations(
        chats: Bool, threads: Bool, archived: Bool, retry: Bool = false
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for list in ListKind.selected(chats: chats, threads: threads, archived: archived) {
                group.addTask { await self.hydrateList(list, nextPage: true, retry: retry) }
            }
        }
    }

    func clearHistoryPresentation() {
        if syncMode == .active, let socket = syncConnection?.socket {
            endMessageSyncAttempt()
            Task { await socket.close() }
        }
        messageStorageFull = false
        clearCachedListPresentation()
        savedSendDecisions.removeAll()
        for model in visibleTimelines() { model.invalidateCachedHistory() }
        replayPendingReads()
    }

    func resumeVisibleHistory() async {
        await withTaskGroup(of: Void.self) { group in
            for model in visibleTimelines() {
                group.addTask { await model.resumeNetworkHistory() }
            }
        }
    }

    func clearCachedListPresentation() {
        refreshGeneration += 1
        for refresh in refreshTasks.values { refresh.task.cancel() }
        refreshTasks.removeAll()
        for task in listHydrationTasks.values { task.cancel() }
        cancelAccountListSync()
        listHydrationTasks.removeAll()
        cancelRowRepairs()
        dirtyLists.removeAll()
        invalidationTask?.cancel()
        invalidationTask = nil
        stateFallbackTask?.cancel()
        stateFallbackTask = nil
        fallbackKeys.removeAll()
        readFenceReconciliations.removeAll()
        savedListsRead.removeAll()
        listReadReceipts.reset()

        var snapshot = state
        snapshot.chats.removeAll()
        snapshot.threads.removeAll()
        snapshot.archivedChats.removeAll()
        snapshot.archivedThreads.removeAll()
        snapshot.listAvailability.removeAll()
        snapshot.savedListHasMore.removeAll()
        snapshot.savedListCursors.removeAll()
        snapshot.savedListPagePhases.removeAll()
        for list in ListKind.allCases {
            snapshot[keyPath: list.phase] = .idle
            snapshot[keyPath: list.refreshing] = false
            snapshot[keyPath: list.refreshFailed] = false
        }
        state = snapshot
        scheduleNotificationExpiry()
    }

    private func loadList(_ list: ListKind) async {
        let requestGeneration = generation
        let cacheRevision = historyCache?.revision
        await hydrateList(list)
        guard generation == requestGeneration, historyCache?.revision == cacheRevision,
            !Task.isCancelled
        else { return }
        let phase = state[keyPath: list.phase]
        guard phase == .idle || phase == .failed else { return }
        await refreshList(list)
    }

    private func hydrateList(_ list: ListKind, nextPage: Bool = false, retry: Bool = false) async {
        let scope = list.cacheScope
        guard let historyCache, historyCache.isAvailable else {
            if nextPage, state.savedListHasMore.contains(scope) {
                state.savedListPagePhases[scope] = .failed
            }
            return
        }
        if let task = listHydrationTasks[list] {
            await task.value
            return
        }
        let cursor = state.savedListCursors[scope]
        guard nextPage ? cursor != nil : !savedListsRead.contains(list) else { return }
        // Appearance and cursor changes can retrigger the footer. Only explicit
        // Retry may repeat a failed cursor; concurrent requests share the task above.
        guard !nextPage || retry || state.savedListPagePhases[scope] != .failed else { return }
        // A saved cursor alone doesn't mean the user has reached the next page.
        if nextPage {
            state.savedListPagePhases[scope] = .loading
        }

        let requestGeneration = generation
        let cacheRevision = historyCache.revision
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == requestGeneration && !Task.isCancelled {
                    listHydrationTasks[list] = nil
                }
            }
            guard generation == requestGeneration, historyCache.revision == cacheRevision,
                !Task.isCancelled
            else { return }
            // Changes during a read may leave its rows older than a targeted removal,
            // a policy change, or a move to the opposite projection. Read again.
            while !Task.isCancelled {
                let listRevision = listStateRevision
                do {
                    let token = try await historyCache.startListPage()
                    guard generation == requestGeneration, historyCache.revision == cacheRevision
                    else { return }
                    restoreListSettings(token.state)
                    let page = try await historyCache.read {
                        try await $0.cachedList(scope, after: cursor)
                    }
                    guard generation == requestGeneration, historyCache.revision == cacheRevision,
                        !Task.isCancelled
                    else { return }
                    guard listRevision == listStateRevision else { continue }
                    let install = ScrollPerformanceTrace.begin("List.SavedPageInstall")
                    defer { ScrollPerformanceTrace.end("List.SavedPageInstall", install) }
                    var snapshot = state
                    savedListsRead.insert(list)
                    if let page {
                        guard !nextPage || page.next != cursor else {
                            state.savedListPagePhases[scope] = .failed
                            return
                        }
                        installSavedListPage(page, list: list, into: &snapshot)
                    } else if nextPage {
                        snapshot.savedListCursors[scope] = nil
                        snapshot.savedListHasMore.remove(scope)
                    }
                    snapshot.savedListPagePhases[scope] = .loaded
                    state = snapshot
                } catch {
                    // Initial cache failure must not block HTTP. A later-page
                    // failure retains visible rows and waits for explicit Retry.
                    if nextPage, generation == requestGeneration,
                        historyCache.revision == cacheRevision, !Task.isCancelled
                    {
                        state.savedListPagePhases[scope] = .failed
                    }
                }
                return
            }
        }
        listHydrationTasks[list] = task
        await task.value
    }

    private func installSavedListPage(
        _ page: CachedListPage, list: ListKind, into snapshot: inout ChatState
    ) {
        let scope = list.cacheScope
        ScrollPerformanceTrace.event("List.SavedPageRows", count: page.items.count)
        listReadReceipts.acceptCached(
            page.items.lazy.compactMap { item -> (ConversationKey, MessageID?)? in
                switch item {
                case .chat(let chat) where chat.kind == .dm:
                    return (item.key, chat.peerLastReadMessageId)
                case .thread(let thread) where thread.chatKind == .dm:
                    return (item.key, thread.peerLastReadMessageId)
                default: return nil
                }
            })
        let loadsChats = list == .chats || list == .archivedChats
        let chats =
            loadsChats
            ? Set(snapshot.chats.lazy.map(\.id)).union(snapshot.archivedChats.lazy.map(\.id)) : []
        let threads =
            loadsChats
            ? []
            : Set(snapshot.threads.lazy.map(\.conversationKey))
                .union(snapshot.archivedThreads.lazy.map(\.conversationKey))
        for item in page.items {
            switch item {
            case .chat(let saved) where !chats.contains(saved.id):
                var row = saved
                if saved.kind == .group, saved.lastMessage?.systemKind?.isMembership == true,
                    (membershipChatSettings?.showMembershipMessages
                        ?? currentUserProfile?.showMembershipMessages) != true
                        || (membershipPolicies[saved.id] ?? saved.membershipMessagePolicy)?.canView
                            != true
                {
                    row = saved.withPreview(nil, preserveActivity: true)
                }
                if list.archived {
                    snapshot.archivedChats.append(displayFilteredSnapshot(row))
                } else {
                    snapshot.chats.append(displayFilteredSnapshot(row))
                }
            case .thread(let row) where !threads.contains(row.conversationKey):
                if list.archived {
                    snapshot.archivedThreads.append(displayFilteredSnapshot(row))
                } else {
                    snapshot.threads.append(displayFilteredSnapshot(row))
                }
            default: break
            }
        }
        if snapshot.listAvailability[scope] == nil {
            snapshot.listAvailability[scope] = .cached(complete: page.complete)
        }
        snapshot.savedListCursors[scope] = page.next
        if page.next != nil {
            snapshot.savedListHasMore.insert(scope)
        } else {
            snapshot.savedListHasMore.remove(scope)
        }
    }

    private struct NativeListFence: Equatable {
        let list: Int?
        let mutation: Int
        let read: Int
        let receipt: Int
        let notification: Int
        let defaults: Int
        let settings: Int
        let membership: Int
    }

    private func nativeListFence(staging: Bool, legacy: Bool = false) -> NativeListFence {
        .init(
            list: staging ? nil : listStateRevision, mutation: listMutationRevision,
            read: legacy || unreadSync.mode == .active ? 0 : readStateVersion,
            receipt: legacy ? 0 : listReadReceipts.currentRevision,
            notification: notificationRevision, defaults: defaultsRevision,
            settings: membershipSettingsRevision, membership: legacy ? 0 : membershipRevision)
    }

    private var listMutationPending: Bool {
        !localStateWrites.isEmpty || !readAcknowledgements.isEmpty
            || membershipSettingsWrites > 0 || notificationDefaultsSaving
            || !groupMutationStates.isEmpty
    }

    private func wakeListSyncAfterMutation() {
        let waiter = listMutationWaiter
        listMutationWaiter = nil
        waiter?.resume()
    }

    private func cancelAccountListSync() {
        accountListSerial += 1
        accountListTask?.cancel()
        accountListTask = nil
        accountListDirty = false
        accountListIgnoresPath = false
        accountListRequestStarted = false
        accountListRequestedScopes.removeAll()
        wakeListSyncAfterMutation()
    }

    /// View loads and manual refreshes join the same sync. Only a change
    /// signal received after dispatch requires another pass.
    private func requestAccountListSync(
        ignoringPath: Bool = false, signal: Bool = false,
        lists: [ListKind] = ListKind.allCases
    ) async {
        guard networkAuthorized, ignoringPath || canFetchHistory,
            historyCache?.isAvailable != false
        else { return }
        accountListIgnoresPath = accountListIgnoresPath || ignoringPath
        accountListRequestedScopes.formUnion(lists)
        if let task = accountListTask {
            if signal && accountListRequestStarted { accountListDirty = true }
            await task.value
            return
        }
        accountListSerial += 1
        let serial = accountListSerial
        let requestGeneration = generation
        let pendingRows = nativeRowTask
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if accountListSerial == serial {
                    accountListTask = nil
                    accountListRequestStarted = false
                    accountListIgnoresPath = false
                    accountListRequestedScopes.removeAll()
                    scheduleNativeRows()
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
                await pendingRows?.value
                repeat {
                    try requireAccountListPass(serial, generation: requestGeneration)
                    accountListDirty = false
                    if listDifferenceSupported == false {
                        try await runLegacyAccountListPass()
                    } else {
                        try await runNativeAccountListPass(
                            serial: serial, generation: requestGeneration)
                        if listDifferenceSupported != false {
                            accountListRequestedScopes.removeAll()
                        }
                    }
                } while accountListDirty || !accountListRequestedScopes.isEmpty
                finishResumeListRefresh(
                    succeeded: !ListKind.allCases.contains {
                        self.state[keyPath: $0.phase] == .failed
                            || self.state[keyPath: $0.refreshFailed]
                    })
            } catch {
                guard accountListSerial == serial, generation == requestGeneration,
                    !(error is CancellationError)
                else { return }
                for list in ListKind.allCases {
                    let hasSaved = state.listAvailability[list.cacheScope] != nil
                    state[keyPath: list.refreshFailed] = hasSaved
                    if !hasSaved { state[keyPath: list.phase] = .failed }
                }
                finishResumeListRefresh(succeeded: false)
                if case APIError.invalidToken = error { await onInvalidToken() }
            }
        }
        accountListTask = task
        await task.value
    }

    private func requireAccountListPass(_ serial: Int, generation expected: Int) throws {
        try Task.checkCancellation()
        guard accountListSerial == serial, generation == expected, networkAuthorized,
            accountListIgnoresPath || canFetchHistory
        else { throw CancellationError() }
    }

    private func runLegacyAccountListPass() async throws {
        // A legacy projection has different membership and cannot reuse native cursors.
        try await historyCache?.invalidateListSync()
        let scopes = accountListRequestedScopes
        accountListRequestStarted = true
        await withTaskGroup(of: Void.self) { group in
            for list in scopes {
                group.addTask {
                    await self.refreshList(
                        list, ignoringPath: self.accountListIgnoresPath, legacyScan: true)
                }
            }
        }
        accountListRequestedScopes.subtract(scopes)
    }

    private func runNativeAccountListPass(
        serial: Int, generation expected: Int
    ) async throws {
        var resetWithoutProgress = false
        while true {
            try requireAccountListPass(serial, generation: expected)
            while listMutationPending {
                await withCheckedContinuation { listMutationWaiter = $0 }
                try requireAccountListPass(serial, generation: expected)
            }
            let token = try await historyCache?.startListPage()
            try requireAccountListPass(serial, generation: expected)
            let receiptVersion = listReadReceipts.snapshot()
            let before = nativeListFence(staging: false)
            for list in accountListRequestedScopes
            where state.listAvailability[list.cacheScope] == nil {
                state[keyPath: list.phase] = .loading
            }
            accountListRequestStarted = true
            let response: ConversationDifference
            do {
                response = try await apiClient.conversationDifference(cursor: token?.cursor)
            } catch APIError.http(status: 404, body: _) {
                try requireAccountListPass(serial, generation: expected)
                listDifferenceSupported = false
                try await runLegacyAccountListPass()
                return
            }
            try requireAccountListPass(serial, generation: expected)
            guard let historyCache, let token else { throw APIError.unavailable }
            let page = try await recoverListEntries(
                response, token: token, cache: historyCache, serial: serial, generation: expected)
            try requireAccountListPass(serial, generation: expected)
            let staging: Bool
            if case .staged = token.request, !page.complete, page.reset == nil {
                staging = true
            } else {
                staging = false
            }
            let fence = NativeListFence(
                list: staging ? nil : before.list, mutation: before.mutation,
                read: before.read, receipt: before.receipt, notification: before.notification,
                defaults: before.defaults, settings: before.settings, membership: before.membership)
            let result = try await historyCache.commitListPage(page, token: token) { [weak self] in
                guard let self else { return false }
                return self.accountListSerial == serial && self.generation == expected
                    && self.networkAuthorized
                    && !self.listMutationPending && self.nativeListFence(staging: staging) == fence
            }
            try requireAccountListPass(serial, generation: expected)
            guard result == .committed else {
                // Reload the durable request state. Never clear a newer cursor.
                continue
            }
            listDifferenceSupported = true
            let racedPublication = nativeListFence(staging: staging) != fence
            if racedPublication {
                accountListDirty = true
                try await reloadInstalledLists(generation: expected, receiptVersion: receiptVersion)
            } else {
                let installs = page.reset == nil && !staging
                if installs {
                    acceptChatSettings(page.chatSettings, coveredByList: true)
                } else if !page.chatSettings.showMembershipMessages {
                    restrictMembershipWhileStaging()
                }
                for chat in page.chats
                where chat.kind == .group && !historyCache.accessRevoked(chat.id) {
                    if installs || !chat.membershipMessagePolicy.canView {
                        acceptMembershipPolicy(
                            chat.membershipMessagePolicy, chatID: chat.id, coveredByList: true)
                    }
                }
                if installs {
                    state.notificationDefaults = page.notificationSettings
                    unreadSync.applyDefaults(page.notificationSettings)
                    if case .staged = token.request {
                        membershipStates.removeAll()
                        membershipRevision += 1
                    }
                    publishListRemovals(page.removed)
                    for chat in page.chats {
                        publishNativeListRead(
                            chat.read, readVersion: before.read, receiptVersion: receiptVersion,
                            personalRevision: page.personalRevision)
                    }
                    for thread in page.threads {
                        publishNativeListRead(
                            thread.read, readVersion: before.read, receiptVersion: receiptVersion,
                            personalRevision: page.personalRevision, direct: thread.chatKind == .dm)
                    }
                    for patch in page.readOnlyPatches {
                        publishNativeListRead(
                            patch, readVersion: before.read, receiptVersion: receiptVersion,
                            personalRevision: page.personalRevision)
                    }
                    if !page.chats.isEmpty || !page.threads.isEmpty || !page.removed.isEmpty
                        || !page.unreadStates.isEmpty || token.state.stagingToken != nil
                    {
                        try await reloadInstalledLists(
                            generation: expected, receiptVersion: receiptVersion)
                    }
                    for list in ListKind.allCases {
                        state.listAvailability[list.cacheScope] = .server(complete: page.complete)
                        state[keyPath: list.phase] = .loaded
                        state[keyPath: list.refreshFailed] = false
                    }
                }
                scheduleNotificationExpiry()
                updateTimelineReadStates()
                notificationPreferenceChanges.send()
            }
            if page.reset != nil {
                if resetWithoutProgress { throw APIError.unexpectedResponse }
                resetWithoutProgress = true
            } else {
                resetWithoutProgress = false
                if page.complete { return }
            }
        }
    }

    /// Resolve all missing patch rows before the original page can install its token.
    private func recoverListEntries(
        _ page: ConversationDifference, token: AccountHistoryCache.ListPageToken,
        cache: AccountHistoryCache, serial: Int, generation expected: Int
    ) async throws -> ConversationDifference {
        guard page.reset == nil else { return page }
        let missing = try await cache.missingListPatchEntries(page.readOnlyPatches, token: token)
        guard !missing.isEmpty else { return page }
        var chats = page.chats
        var threads = page.threads
        var removed = page.removed
        let keys = Set(missing)
        guard keys.count == missing.count else { throw APIError.unexpectedResponse }
        for offset in stride(from: 0, to: missing.count, by: 100) {
            try requireAccountListPass(serial, generation: expected)
            let selection = Array(missing[offset..<min(offset + 100, missing.count)])
            let entries = try await apiClient.getEntries(conversations: selection)
            try entries.validateSelection(Set(selection))
            guard entries.sharedRevision >= page.sharedRevision,
                entries.personalRevision >= page.personalRevision
            else { throw APIError.unexpectedResponse }
            chats.append(contentsOf: entries.chats)
            threads.append(contentsOf: entries.threads)
            removed.append(contentsOf: entries.removed)
        }
        // A parent that disappears between the two snapshots invalidates its older child rows.
        let removedParents = Set(removed.lazy.filter { $0.threadId == nil }.map(\.chatId))
        threads.removeAll { removedParents.contains($0.read.key.chatID) }
        return .init(
            cursor: page.cursor, complete: page.complete, reset: page.reset,
            chatSettings: page.chatSettings, notificationSettings: page.notificationSettings,
            sharedRevision: page.sharedRevision, personalRevision: page.personalRevision,
            chats: chats, threads: threads,
            unreadStates: page.unreadStates.filter { !keys.contains($0.state.conversation) },
            removed: removed)
    }

    private func publishNativeListRead(
        _ read: ListReadState, readVersion: Int, receiptVersion: Int, personalRevision: Int64,
        direct: Bool? = nil
    ) {
        let key = read.key
        guard historyCache?.accessRevoked(key.chatID) != true else { return }
        _ = resolveReadSnapshot(read.state.readState, key: key, version: readVersion)
        if key.threadID != nil {
            // Archived read summaries contain effective silence, not the saved preference.
            let muted =
                read.state.archived ? membershipStates[key]?.muted ?? false : read.state.muted
            cacheMembership(
                .init(subscribed: true, archived: read.state.archived, muted: muted), key: key)
        } else {
            let kind: ChatKind = read.state.category == .dm ? .dm : .group
            notificationSnapshots[key.chatID] = .init(
                chatId: key.chatID, kind: kind, archived: read.state.archived,
                muteOverride: read.state.muteOverride, mutedUntil: read.state.mutedUntil,
                isMuted: read.state.muted)
        }
        if read.state.category != .group, direct != false {
            acceptNativeListReceipt(
                read.peerLastReadMessageId, key: key, version: receiptVersion,
                personalRevision: personalRevision,
                knownOnly: direct != true && read.state.category == .thread
                    && read.peerLastReadMessageId == nil)
        }
    }

    private func publishListRemovals(_ removed: [ConversationRef]) {
        for reference in removed {
            if let threadID = reference.threadId {
                let key = ConversationKey(chatID: reference.chatId, threadID: threadID.description)
                cacheMembership(.init(subscribed: false, archived: false), key: key)
                unreadSync.membership(reference, status: .init(subscribed: false, archived: false))
            } else {
                unreadSync.revoke(reference.chatId)
                notificationSnapshots.removeValue(forKey: reference.chatId)
                for key in membershipStates.keys.filter({ $0.chatID == reference.chatId }) {
                    cacheMembership(.init(subscribed: false, archived: false), key: key)
                }
            }
        }
    }

    private func restoreListSettings(_ saved: ListSyncState) {
        if saved.stagedChatSettings?.showMembershipMessages == false {
            restrictMembershipWhileStaging(installed: saved.installedChatSettings)
        } else if let settings = saved.installedChatSettings {
            acceptChatSettings(settings, coveredByList: true)
        }
        if let defaults = saved.installedNotificationSettings,
            defaults != state.notificationDefaults
        {
            state.notificationDefaults = defaults
            unreadSync.applyDefaults(defaults)
        }
    }

    private func restrictMembershipWhileStaging(installed: ChatSettings? = nil) {
        let showUnreadMessageCount =
            installed?.showUnreadMessageCount
            ?? membershipChatSettings?.showUnreadMessageCount
            ?? currentUserProfile?.showUnreadMessageCount
            ?? false
        acceptChatSettings(
            .init(showMembershipMessages: false, showUnreadMessageCount: showUnreadMessageCount),
            coveredByList: true)
    }

    /// Activity boundaries are rebuilt after membership or order changes. Read only
    /// the number of rows already displayed; archived scopes remain demand-loaded.
    private func reloadInstalledLists(generation expected: Int, receiptVersion: Int) async throws {
        guard let historyCache else { throw APIError.unavailable }
        let cacheRevision = historyCache.revision
        let token = try await historyCache.startListPage()
        guard generation == expected, historyCache.revision == cacheRevision else {
            throw CancellationError()
        }
        restoreListSettings(token.state)
        while true {
            let version = nativeListFence(staging: false)
            let scopes = ListKind.allCases.filter { !$0.archived || savedListsRead.contains($0) }
            let limits = Dictionary(
                uniqueKeysWithValues: scopes.map { list in
                    let count =
                        switch list {
                        case .chats: state.chats.count
                        case .threads: state.threads.count
                        case .archivedChats: state.archivedChats.count
                        case .archivedThreads: state.archivedThreads.count
                        }
                    return (list.cacheScope, max(50, count))
                })
            // A visible timeline can be outside the loaded list pages (for example an archived DM).
            var timelineKeys = Set<ConversationKey>()
            for model in visibleTimelines() {
                timelineKeys.insert(.init(chatID: model.chatID, threadID: model.threadID))
                if model.threadID != nil { timelineKeys.insert(.init(chatID: model.chatID)) }
            }
            let (projections, offscreen) = try await historyCache.read { [timelineKeys] store in
                try await store.cachedListProjection(limits: limits, watchedKeys: timelineKeys)
            }
            guard generation == expected, historyCache.revision == cacheRevision, !Task.isCancelled
            else { throw CancellationError() }
            if nativeListFence(staging: false) != version { continue }
            func acceptPolicy(_ item: CachedConversation) {
                if case .chat(let chat) = item, chat.kind == .group,
                    let policy = chat.membershipMessagePolicy
                {
                    acceptMembershipPolicy(policy, chatID: chat.id, coveredByList: true)
                }
            }
            for page in projections.values {
                for item in page.items { acceptPolicy(item) }
            }
            for item in offscreen {
                acceptPolicy(item)
                switch item {
                case .chat(let chat):
                    _ = resolveReadSnapshot(chat.readState, key: item.key, version: version.read)
                    if chat.kind == .dm {
                        acceptNativeListReceipt(
                            chat.peerLastReadMessageId, key: item.key, version: receiptVersion)
                    }
                case .thread(let thread):
                    _ = resolveReadSnapshot(thread.readState, key: item.key, version: version.read)
                    cacheMembership(
                        .init(
                            subscribed: true, archived: thread.archived,
                            muted: thread.isMuted ?? membershipStates[item.key]?.muted ?? false),
                        key: item.key)
                    if thread.chatKind == .dm {
                        acceptNativeListReceipt(
                            thread.peerLastReadMessageId, key: item.key, version: receiptVersion)
                    }
                }
            }
            var snapshot = state
            for list in scopes {
                let page = projections[list.cacheScope]
                switch list {
                case .chats: snapshot.chats = []
                case .threads: snapshot.threads = []
                case .archivedChats: snapshot.archivedChats = []
                case .archivedThreads: snapshot.archivedThreads = []
                }
                for item in page?.items ?? [] {
                    switch item {
                    case .chat(let chat):
                        let read = resolveReadSnapshot(
                            chat.readState, key: .init(chatID: chat.id), version: version.read)
                        let row = displayFilteredSnapshot(chat.withReadState(read))
                        if row.kind == .dm {
                            acceptNativeListReceipt(
                                row.peerLastReadMessageId, key: item.key, version: receiptVersion)
                        }
                        notificationSnapshots[row.id] = .init(
                            chatId: row.id, kind: row.kind, archived: row.archived,
                            muteOverride: row.muteOverride, mutedUntil: row.mutedUntil,
                            isMuted: row.notificationMuted(defaults: state.notificationDefaults))
                        if list.archived {
                            snapshot.archivedChats.append(row)
                        } else {
                            snapshot.chats.append(row)
                        }
                    case .thread(let thread):
                        let read = resolveReadSnapshot(
                            thread.readState, key: thread.conversationKey, version: version.read)
                        let row = displayFilteredSnapshot(thread.withReadState(read))
                        if row.chatKind == .dm {
                            acceptNativeListReceipt(
                                row.peerLastReadMessageId, key: item.key, version: receiptVersion)
                        }
                        cacheMembership(
                            .init(
                                subscribed: true, archived: row.archived,
                                muted: row.isMuted ?? membershipStates[row.conversationKey]?.muted
                                    ?? false),
                            key: row.conversationKey)
                        if list.archived {
                            snapshot.archivedThreads.append(row)
                        } else {
                            snapshot.threads.append(row)
                        }
                    }
                }
                savedListsRead.insert(list)
                snapshot.savedListCursors[list.cacheScope] = page?.next
                snapshot.savedListPagePhases[list.cacheScope] = .loaded
                if page?.next != nil {
                    snapshot.savedListHasMore.insert(list.cacheScope)
                } else {
                    snapshot.savedListHasMore.remove(list.cacheScope)
                }
                snapshot.listAvailability[list.cacheScope] = .cached(
                    complete: page?.complete ?? false)
            }
            state = snapshot
            return
        }
    }

    private func refreshList(
        _ list: ListKind, ignoringPath: Bool = false, legacyScan: Bool = false
    ) async {
        guard networkAuthorized && (ignoringPath || canFetchHistory) else { return }
        if !legacyScan {
            await requestAccountListSync(ignoringPath: ignoringPath, lists: [list])
            return
        }
        let requestGeneration = generation
        let currentRefresh = refreshGeneration
        if let refresh = refreshTasks[list] {
            await refresh.task.value
            guard ignoringPath, !refresh.ignoresPath, !canFetchHistory, networkAuthorized,
                generation == requestGeneration, refreshGeneration == currentRefresh,
                !Task.isCancelled
            else { return }
            if let newer = refreshTasks[list] {
                await newer.task.value
                return
            }
        }
        let task = Task { [weak self] in
            guard let self, self.generation == requestGeneration,
                self.refreshGeneration == currentRefresh, !Task.isCancelled
            else { return }
            defer {
                if self.generation == requestGeneration && self.refreshGeneration == currentRefresh
                {
                    self.refreshTasks[list] = nil
                    self.state[keyPath: list.refreshing] = false
                }
            }
            self.state[keyPath: list.refreshing] = true
            repeat {
                self.dirtyLists.remove(list)
                await self.refreshSnapshot(
                    list, generation: requestGeneration, refreshGeneration: currentRefresh,
                    ignoringPath: ignoringPath)
            } while self.generation == requestGeneration && self.refreshGeneration == currentRefresh
                && self.networkAuthorized && (ignoringPath || self.canFetchHistory)
                && self.dirtyLists.contains(list) && !Task.isCancelled
        }
        refreshTasks[list] = (task, ignoringPath)
        await task.value
    }

    private func refreshSnapshot(
        _ list: ListKind, generation requestGeneration: Int, refreshGeneration currentRefresh: Int,
        ignoringPath: Bool
    ) async {
        let initiallyLoaded = state[keyPath: list.phase] == .loaded
        var listRevision = listStateRevision
        let readVersion = readStateVersion
        let receiptVersion = listReadReceipts.snapshot()
        if !initiallyLoaded { state[keyPath: list.phase] = .loading }
        do {
            var cursor: String?
            var cursors = Set<String>()
            var seen = Set<ConversationKey>()
            repeat {
                if membershipSettingsWrites > 0 {
                    _ = try await serializeGroupMutation(chatID: "\0membership-settings") {}
                }
                try checkListSnapshot(
                    list, generation: requestGeneration, refresh: currentRefresh,
                    revision: listRevision,
                    ignoringPath: ignoringPath)
                let settingsRevision = membershipSettingsRevision
                let prefixCount = seen.count
                let scope = list.cacheScope
                let items: [CachedConversation]
                let mergeRows: (inout ChatState, Bool) -> Bool
                switch list {
                case .chats, .archivedChats:
                    let response = try await fetchChatList(list, after: cursor)
                    try checkListSnapshot(
                        list, generation: requestGeneration, refresh: currentRefresh,
                        revision: listRevision, settingsRevision: settingsRevision,
                        ignoringPath: ignoringPath)
                    cursor = response.nextCursor
                    if let cursor, !cursors.insert(cursor).inserted { throw APIError.unavailable }

                    if let settings = response.chatSettings { acceptChatSettings(settings) }
                    var rows: [ChatListItem] = []
                    var keys = Set<String>()
                    for raw in response.chats where raw.archived == list.archived {
                        let key = ConversationKey(chatID: raw.id)
                        guard seen.insert(key).inserted else { continue }
                        rowRevisions[key, default: 0] += 1
                        keys.insert(raw.id)
                        if let policy = raw.membershipMessagePolicy {
                            acceptMembershipPolicy(policy, chatID: raw.id)
                        }
                        let read = resolveReadSnapshot(
                            raw.readState, key: key, version: readVersion)
                        let row = displayFilteredSnapshot(raw.withReadState(read))
                        rows.append(row)
                        notificationSnapshots[row.id] = .init(
                            chatId: row.id, kind: row.kind, archived: row.archived,
                            muteOverride: row.muteOverride, mutedUntil: row.mutedUntil,
                            isMuted: row.notificationMuted(defaults: state.notificationDefaults))
                        acceptListReadReceipt(.chat(row), version: receiptVersion)
                    }
                    // Settings/policies accepted above already filter the current page and
                    // earlier rows. A different refresh still has to revalidate its baseline.
                    dirtyLists.remove(list)
                    items = rows.map(CachedConversation.chat)
                    mergeRows = { snapshot, complete in
                        let target: WritableKeyPath<ChatState, [ChatListItem]> =
                            list.archived ? \.archivedChats : \.chats
                        let opposite: WritableKeyPath<ChatState, [ChatListItem]> =
                            list.archived ? \.chats : \.archivedChats
                        snapshot[keyPath: target] = self.mergeListPage(
                            rows, into: snapshot[keyPath: target], prefixCount: prefixCount,
                            keys: keys, complete: complete, key: \.id)
                        guard snapshot[keyPath: opposite].contains(where: { keys.contains($0.id) })
                        else { return false }
                        snapshot[keyPath: opposite].removeAll { keys.contains($0.id) }
                        return true
                    }
                case .threads, .archivedThreads:
                    let response = try await fetchThreadList(list, before: cursor)
                    try checkListSnapshot(
                        list, generation: requestGeneration, refresh: currentRefresh,
                        revision: listRevision, settingsRevision: settingsRevision,
                        ignoringPath: ignoringPath)
                    cursor = response.nextCursor
                    if let cursor, !cursors.insert(cursor).inserted {
                        Self.logger.error(
                            "Thread list refresh failed: server repeated a pagination cursor")
                        throw APIError.unavailable
                    }
                    var rows: [ThreadListItem] = []
                    var keys = Set<ConversationKey>()
                    for raw in response.threads where raw.archived == list.archived {
                        let key = raw.conversationKey
                        guard seen.insert(key).inserted else { continue }
                        rowRevisions[key, default: 0] += 1
                        keys.insert(key)
                        let read = resolveReadSnapshot(
                            raw.readState, key: key, version: readVersion)
                        let row = displayFilteredSnapshot(raw.withReadState(read))
                        rows.append(row)
                        acceptListReadReceipt(.thread(row), version: receiptVersion)
                        cacheMembership(
                            .init(
                                subscribed: true, archived: row.archived, muted: row.isMuted == true
                            ), key: key)
                    }
                    items = rows.map(CachedConversation.thread)
                    mergeRows = { snapshot, complete in
                        let target: WritableKeyPath<ChatState, [ThreadListItem]> =
                            list.archived ? \.archivedThreads : \.threads
                        let opposite: WritableKeyPath<ChatState, [ThreadListItem]> =
                            list.archived ? \.threads : \.archivedThreads
                        snapshot[keyPath: target] = self.mergeListPage(
                            rows, into: snapshot[keyPath: target], prefixCount: prefixCount,
                            keys: keys, complete: complete, key: \.conversationKey)
                        guard
                            snapshot[keyPath: opposite].contains(where: {
                                keys.contains($0.conversationKey)
                            })
                        else { return false }
                        snapshot[keyPath: opposite].removeAll { keys.contains($0.conversationKey) }
                        return true
                    }
                }

                let complete = cursor == nil
                let membership = complete ? seen : nil
                if let historyCache {
                    // Other legacy scopes can accept their own snapshots while this
                    // write waits. Fence read/receipt changes only for these keys.
                    let fence = nativeListFence(staging: false, legacy: true)
                    let rows = items.map { item in
                        (
                            key: item.key, read: readStateVersions[item.key, default: 0],
                            receipt: listReadReceipts.currentVersion(for: item.key),
                            privacy: historyCache.privacyStamp(chatID: item.key.chatID)
                        )
                    }
                    let accepting: @MainActor () -> Bool = { [weak self] in
                        guard let self else { return false }
                        return self.generation == requestGeneration
                            && self.refreshGeneration == currentRefresh && self.networkAuthorized
                            && self.nativeListFence(staging: false, legacy: true) == fence
                            && rows.allSatisfy {
                                self.readStateVersions[$0.key, default: 0] == $0.read
                                    && self.listReadReceipts.currentVersion(for: $0.key)
                                        == $0.receipt
                                    && historyCache.privacyStamp(chatID: $0.key.chatID)
                                        == $0.privacy
                            }
                    }
                    let committed = try await historyCache.commitLegacyList(
                        scope, items: items, seen: membership, accepting: accepting)
                    guard committed, accepting()
                    else {
                        dirtyLists.insert(list)
                        throw CancellationError()
                    }
                }
                // Other scopes can publish while the cache write is suspended.
                // Merge into current state instead of restoring an older whole-account snapshot.
                var snapshot = state
                if mergeRows(&snapshot, complete) { listStateRevision += 1 }
                snapshot.listAvailability[scope] = .server(complete: complete || initiallyLoaded)
                if complete {
                    snapshot[keyPath: list.phase] = .loaded
                    snapshot[keyPath: list.refreshFailed] = false
                    snapshot.savedListCursors[scope] = nil
                    snapshot.savedListPagePhases[scope] = .loaded
                    snapshot.savedListHasMore.remove(scope)
                }
                state = snapshot
                scheduleNotificationExpiry()
                updateTimelineReadStates()
                fallbackConversationStates()
                listRevision = listStateRevision
                if !complete { await Task.yield() }
            } while cursor != nil
        } catch {
            guard generation == requestGeneration, refreshGeneration == currentRefresh else {
                return
            }
            if error is CancellationError {
                if !initiallyLoaded { state[keyPath: list.phase] = .idle }
                return
            }
            state[keyPath: list.refreshFailed] = initiallyLoaded
            if !initiallyLoaded { state[keyPath: list.phase] = .failed }
            if case APIError.invalidToken = error { await onInvalidToken() }
        }
    }

    private func checkListSnapshot(
        _ list: ListKind, generation requestGeneration: Int, refresh currentRefresh: Int,
        revision: Int, settingsRevision: Int? = nil, ignoringPath: Bool
    ) throws {
        try Task.checkCancellation()
        guard generation == requestGeneration, refreshGeneration == currentRefresh,
            networkAuthorized && (ignoringPath || canFetchHistory)
        else { throw CancellationError() }
        guard listStateRevision == revision,
            settingsRevision.map({
                membershipSettingsRevision == $0 && membershipSettingsWrites == 0
            }) ?? true
        else {
            dirtyLists.insert(list)
            throw CancellationError()
        }
    }

    // The accepted prefix retains the server's ordering. The untouched tail is
    // removed only by the final successful page, never by a partial refresh.
    private func mergeListPage<Row, Key: Hashable>(
        _ rows: [Row], into previous: [Row], prefixCount: Int, keys: Set<Key>,
        complete: Bool, key: KeyPath<Row, Key>
    ) -> [Row] {
        var merged = Array(previous.prefix(prefixCount))
        merged.append(contentsOf: rows)
        if !complete {
            merged.append(
                contentsOf: previous.dropFirst(prefixCount).filter {
                    !keys.contains($0[keyPath: key])
                })
        }
        return merged
    }

    private func fetchChatList(_ list: ListKind, after cursor: String?) async throws
        -> ListChatsResponse
    {
        try await apiClient.listChats(query: .init(after: cursor, archived: list.archived))
    }

    private func fetchThreadList(_ list: ListKind, before cursor: String?) async throws
        -> ListThreadsResponse
    {
        try await apiClient.listThreads(query: .init(before: cursor, archived: list.archived))
    }

    func refreshActiveConversations() async {
        await requestAccountListSync(lists: [.chats, .threads])
    }

    func refreshArchivedConversations() async {
        await requestAccountListSync(lists: [.archivedChats, .archivedThreads])
    }

    func pendingListAction(for conversation: ConversationKey) -> ConversationListAction? {
        pendingListActions[conversation]
    }

    func performListAction(_ action: ConversationListAction, conversation: ConversationKey) async {
        guard canFetchHistory, pendingListActions[conversation] == nil else { return }
        let requestGeneration = generation
        let cacheRevision = historyCache?.revision
        pendingListActions[conversation] = action
        listActionError = nil
        defer {
            if generation == requestGeneration {
                pendingListActions.removeValue(forKey: conversation)
                if action == .markUnread { replayPendingReads() }
            }
        }
        do {
            try await serializeGroupMutation(chatID: conversation.chatID) {
                guard self.generation == requestGeneration,
                    self.historyCache?.revision == cacheRevision
                else { throw CancellationError() }
                await self.performListActionRequest(
                    action, conversation: conversation, generation: requestGeneration,
                    cacheRevision: cacheRevision)
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration, !Task.isCancelled else { return }
            listActionError = AppLanguage.localized(
                "Couldn’t update conversation. Please try again.")
            if case APIError.invalidToken = error { await onInvalidToken() }
        }
    }

    private func performListActionRequest(
        _ action: ConversationListAction, conversation: ConversationKey,
        generation requestGeneration: Int, cacheRevision: UInt64?
    ) async {
        if action != .markRead { beginLocalStateWrite(conversation) }
        defer {
            if action != .markRead {
                finishLocalStateWrite(conversation, generation: requestGeneration)
            }
        }
        let item: ConversationListItem
        if let threadID = conversation.threadID {
            guard let thread = thread(chatID: conversation.chatID, threadID: threadID) else {
                return
            }
            item = .thread(thread)
        } else {
            guard let chat = chat(id: conversation.chatID) else { return }
            item = .chat(chat)
        }

        do {
            try Task.checkCancellation()
            switch action {
            case .archive, .unarchive:
                let archived = action == .archive
                var restoredMute: Bool?
                if let threadID = conversation.threadID {
                    if archived {
                        try await apiClient.archiveThread(
                            chatID: conversation.chatID, threadID: threadID)
                    } else {
                        restoredMute = try await savedMuteBeforeUnarchive(
                            chatID: conversation.chatID, threadID: threadID)
                        guard generation == requestGeneration,
                            historyCache?.revision == cacheRevision
                        else { return }
                        try await apiClient.unarchiveThread(
                            chatID: conversation.chatID, threadID: threadID)
                    }
                } else if archived {
                    try await apiClient.archiveChat(chatID: conversation.chatID)
                } else {
                    try await apiClient.unarchiveChat(chatID: conversation.chatID)
                }
                guard generation == requestGeneration, historyCache?.revision == cacheRevision
                else { return }
                // Move only after server acceptance and retain any read/preview updates
                // received while the mutation was in flight.
                unreadSync.setArchive(unreadScope(conversation), archived: archived)
                switch item {
                case .chat(let original):
                    let latest = chat(id: original.id) ?? original
                    applyArchiveState(to: latest, archived: archived)
                case .thread(let original):
                    let latest =
                        thread(
                            chatID: original.chatId,
                            threadID: original.threadRootMessage.id.description)
                        ?? original
                    install(latest.withArchived(archived, muted: restoredMute))
                }
            case .muteThread, .unmuteThread:
                guard case .thread(let original) = item, !original.archived,
                    let threadID = conversation.threadID
                else { return }
                let muted = action == .muteThread
                try await apiClient.setThreadMuted(
                    chatID: conversation.chatID, threadID: threadID, muted: muted)
                guard generation == requestGeneration, historyCache?.revision == cacheRevision,
                    let current = thread(chatID: conversation.chatID, threadID: threadID)
                else { return }
                applyMembership(
                    .init(subscribed: true, archived: current.archived, muted: muted),
                    key: conversation)
            case .notificationSettings:
                // The list opens the shared notification chooser; no implicit mutation.
                return
            case .markRead:
                guard item.unreadCount > 0, let messageID = item.readThroughMessageID else {
                    return
                }
                try await markRead(
                    chatID: conversation.chatID, threadID: conversation.threadID,
                    messageID: messageID)
                guard generation == requestGeneration else { return }
            case .markUnread:
                guard case .chat(let chat) = item, chat.unreadCount == 0, chat.lastMessage != nil
                else { return }
                // Do not let a previously handed-off local read race this rewind
                // on the server. The pending list action blocks new automatic reads.
                if let acknowledgement = readAcknowledgements[conversation] {
                    _ = try? await acknowledgement.task.value
                }
                try Task.checkCancellation()
                guard generation == requestGeneration, canFetchHistory else { return }
                let response = try await apiClient.markChatUnread(chatID: conversation.chatID)
                guard generation == requestGeneration else { return }
                if unreadSync.mode == .active
                    || unreadSyncConfirmedForAccount && unreadSync.mode != .legacy
                {
                    // The legacy mutation response lacks a personal revision. Its
                    // socket event or fresh selection supplies the authoritative rewind.
                    invalidatePendingRead(conversation)
                    unreadSync.invalidate(unreadScope(conversation))
                } else {
                    applyReadState(
                        response, chatID: conversation.chatID, threadID: nil, resetWatermark: true)
                }
            }
            if action != .markRead { listStateRevision += 1 }
            if conversation.threadID != nil, action == .archive || action == .unarchive {
                applyMembership(
                    .init(
                        subscribed: true, archived: action == .archive,
                        muted: membershipStates[conversation]?.muted ?? false), key: conversation)
            }
        } catch {
            guard generation == requestGeneration, !(error is CancellationError), !Task.isCancelled
            else { return }
            listActionError = AppLanguage.localized(
                "Couldn’t update conversation. Please try again.")
            // markRead owns its invalid-token handling, including notification cursors.
            if action != .markRead, case APIError.invalidToken = error { await onInvalidToken() }
        }
    }

    func chat(id: String) -> ChatListItem? {
        state.chats.first { $0.id == id } ?? state.archivedChats.first { $0.id == id }
    }

    private func thread(chatID: String, threadID: String) -> ThreadListItem? {
        state.threads.first {
            $0.chatId == chatID && $0.threadRootMessage.id.description == threadID
        }
            ?? state.archivedThreads.first {
                $0.chatId == chatID && $0.threadRootMessage.id.description == threadID
            }
    }

    /// Legacy events without an absolute membership status require an HTTP reread.
    let threadSubscriptionInvalidations = PassthroughSubject<ConversationKey, Never>()
    let threadSubscriptionChanges =
        PassthroughSubject<(key: ConversationKey, status: ThreadSubscriptionStatus), Never>()

    private func cacheMembership(_ status: ThreadSubscriptionStatus, key: ConversationKey) {
        guard membershipStates[key] != status else { return }
        membershipStates[key] = status
        membershipRevision += 1
        threadSubscriptionChanges.send((key: key, status: status))
    }

    private func applyMembership(_ status: ThreadSubscriptionStatus, key: ConversationKey) {
        unreadSync.membership(unreadScope(key), status: status)
        guard membershipStates[key] != status else { return }
        cacheMembership(status, key: key)
        listStateRevision += 1
        rowRevisions[key, default: 0] += 1
        if !status.subscribed {
            if state.threads.contains(where: { $0.conversationKey == key }) {
                state.threads.removeAll { $0.conversationKey == key }
            }
            if state.archivedThreads.contains(where: { $0.conversationKey == key }) {
                state.archivedThreads.removeAll { $0.conversationKey == key }
            }
            removeCachedListRow(key)
        } else if let threadID = key.threadID,
            let current = thread(chatID: key.chatID, threadID: threadID)
        {
            let changedMute = (current.isMuted == true) != status.muted
            install(current.withArchived(status.archived, muted: changedMute ? status.muted : nil))
        } else {
            reconcileRow(key)
        }
    }

    func threadSubscriptionStatus(chatID: String, threadID: String) async throws
        -> ThreadSubscriptionStatus
    {
        try Task.checkCancellation()
        let requestGeneration = generation
        let key = ConversationKey(chatID: chatID, threadID: threadID)
        if let cached = membershipStates[key] { return cached }
        let revision = membershipRevision
        do {
            let status = try await apiClient.threadSubscriptionStatus(
                chatID: chatID, threadID: threadID)
            try Task.checkCancellation()
            guard generation == requestGeneration else { throw CancellationError() }
            if membershipRevision != revision {
                if let current = membershipStates[key] { return current }
                throw CancellationError()
            }
            cacheMembership(status, key: key)
            return status
        } catch {
            guard generation == requestGeneration else { throw CancellationError() }
            if case APIError.invalidToken = error { await onInvalidToken() }
            throw error
        }
    }

    /// Native list sync folds archive into effective silence. Only the subscription
    /// endpoint can recover the preference when an archived row has no saved value.
    private func savedMuteBeforeUnarchive(chatID: String, threadID: String) async throws -> Bool? {
        let key = ConversationKey(chatID: chatID, threadID: threadID)
        let row = thread(chatID: chatID, threadID: threadID)
        if let muted = row?.isMuted { return muted }
        if historyCache?.isAvailable == true {
            return try await apiClient.threadSubscriptionStatus(chatID: chatID, threadID: threadID)
                .muted
        }
        // Legacy rows can omit muted. The membership cache defaults that omission
        // to false for display, which isn't an explicit preference to write back.
        return membershipStates[key]?.muted == true ? true : nil
    }

    /// Applies a thread-detail subscription change and returns the resulting state.
    ///
    /// Serialized with list swipe actions for the same chat; thread lists move only
    /// after server acceptance; unknown rows are reconciled by their root identifier.
    func changeThreadSubscription(
        _ change: ThreadSubscriptionChange, chatID: String, threadID: String
    ) async throws -> ThreadSubscriptionStatus {
        let requestGeneration = generation
        let key = ConversationKey(chatID: chatID, threadID: threadID)
        beginLocalStateWrite(key)
        defer { finishLocalStateWrite(key, generation: requestGeneration) }
        let status: ThreadSubscriptionStatus = try await serializeGroupMutation(chatID: chatID) {
            guard self.generation == requestGeneration else { throw CancellationError() }
            do {
                let muted =
                    self.membershipStates[key]?.muted
                    ?? (self.thread(chatID: chatID, threadID: threadID)?.isMuted == true)
                switch change {
                case .mute(let value):
                    try await self.apiClient.setThreadMuted(
                        chatID: chatID, threadID: threadID, muted: value)
                    return ThreadSubscriptionStatus(
                        subscribed: true, archived: self.membershipStates[key]?.archived ?? false,
                        muted: value)
                case .subscribe:
                    try await self.apiClient.subscribeThread(chatID: chatID, threadID: threadID)
                    return ThreadSubscriptionStatus(subscribed: true, archived: false, muted: muted)
                case .archive:
                    try await self.apiClient.archiveThread(chatID: chatID, threadID: threadID)
                    return ThreadSubscriptionStatus(subscribed: true, archived: true, muted: muted)
                case .unarchive:
                    let restored = try await self.savedMuteBeforeUnarchive(
                        chatID: chatID, threadID: threadID)
                    guard self.generation == requestGeneration else { throw CancellationError() }
                    try await self.apiClient.unarchiveThread(chatID: chatID, threadID: threadID)
                    return ThreadSubscriptionStatus(
                        subscribed: true, archived: false, muted: restored ?? muted)
                }
            } catch {
                guard self.generation == requestGeneration else { throw CancellationError() }
                if case APIError.invalidToken = error { await self.onInvalidToken() }
                throw error
            }
        }
        guard generation == requestGeneration else { throw CancellationError() }
        applyMembership(status, key: key)
        return status
    }

    private func install(_ chat: ChatListItem) {
        let read = unreadSync.value(.init(chatId: chat.id))?.readState
        let chat = displayFilteredSnapshot(read.map { chat.withReadState($0) } ?? chat)
        let previousExpiry = self.chat(id: chat.id)?.mutedUntil
        conversationReadStates[.init(chatID: chat.id)] = .init(
            lastReadMessageId: chat.lastReadMessageId, unreadCount: chat.unreadCount,
            unreadMentions: chat.unreadMentions, unreadReactions: chat.unreadReactions)
        let target: WritableKeyPath<ChatState, [ChatListItem]> =
            chat.archived ? \.archivedChats : \.chats
        let other: WritableKeyPath<ChatState, [ChatListItem]> =
            chat.archived ? \.chats : \.archivedChats
        if state[keyPath: other].contains(where: { $0.id == chat.id }) {
            state[keyPath: other].removeAll { $0.id == chat.id }
        }
        if let index = state[keyPath: target].firstIndex(where: { $0.id == chat.id }) {
            if state[keyPath: target][index] != chat {
                state[keyPath: target][index] = chat
                persistListRow(.chat(chat))
            }
        } else {
            state[keyPath: target].insert(chat, at: 0)
            persistListRow(.chat(chat))
        }
        if previousExpiry != chat.mutedUntil { scheduleNotificationExpiry() }
    }

    private func install(_ thread: ThreadListItem) {
        let read = unreadSync.value(unreadScope(thread.conversationKey))?.readState
        let thread = displayFilteredSnapshot(read.map { thread.withReadState($0) } ?? thread)
        conversationReadStates[thread.conversationKey] = .init(
            lastReadMessageId: thread.lastReadMessageId, unreadCount: thread.unreadCount,
            unreadMentions: thread.unreadMentions, unreadReactions: thread.unreadReactions)
        let target: WritableKeyPath<ChatState, [ThreadListItem]> =
            thread.archived ? \.archivedThreads : \.threads
        let other: WritableKeyPath<ChatState, [ThreadListItem]> =
            thread.archived ? \.threads : \.archivedThreads
        if state[keyPath: other].contains(where: { $0.conversationKey == thread.conversationKey }) {
            state[keyPath: other].removeAll { $0.conversationKey == thread.conversationKey }
        }
        if let index = state[keyPath: target].firstIndex(where: {
            $0.chatId == thread.chatId && $0.threadRootMessage.id == thread.threadRootMessage.id
        }) {
            if state[keyPath: target][index] != thread {
                state[keyPath: target][index] = thread
                persistListRow(.thread(thread))
            }
        } else {
            state[keyPath: target].insert(thread, at: 0)
            persistListRow(.thread(thread))
        }
        cacheMembership(
            .init(subscribed: true, archived: thread.archived, muted: thread.isMuted == true),
            key: thread.conversationKey)
    }

    private func persistListRow(_ item: CachedConversation) {
        historyCache?.submit { db, epoch in try await db.cacheConversation(item, epoch: epoch) }
    }

    private func removeCachedListRow(_ key: ConversationKey) {
        historyCache?.submit(required: true) { db, epoch in
            try await db.removeCachedConversation(key, epoch: epoch)
        }
    }

    private func applyArchiveState(to chat: ChatListItem, archived: Bool) {
        install(
            chat.withNotificationState(
                mutedUntil: chat.mutedUntil, muteOverride: chat.muteOverride,
                isMuted: chat.isMuted, archived: archived))
    }

    func canPresentThreadParent(chatID: String) -> Bool {
        historyCache?.accessRevoked(chatID) != true
    }

    /// Resolves only a missing thread root, preserving the session fence used by other reads.
    func threadRoot(for key: ConversationKey) async throws -> MessageResponse {
        guard let threadID = key.threadID, let messageID = MessageID(threadID) else {
            throw APIError.unexpectedResponse
        }
        let requestGeneration = generation
        let root = try await performGroupRequest(generation: requestGeneration) {
            try await apiClient.getMessage(chatID: key.chatID, messageID: messageID)
        }
        guard root.chatId == key.chatID, root.id == messageID, root.replyRootId == nil else {
            throw APIError.unexpectedResponse
        }
        return root
    }

    /// Payload identifiers are hints; authorize the message before resolving its
    /// actual root/thread scope, including parents absent from the visible list.
    func resolveMessageLink(chatID: String, messageID: MessageID) async throws
        -> (MessageResponse, ChatListItem)
    {
        let requestGeneration = generation
        return try await performGroupRequest(generation: requestGeneration) {
            async let infoRequest = groupInfo(chatID: chatID)
            async let messageRequest = apiClient.getMessage(chatID: chatID, messageID: messageID)
            let (info, message) = try await (infoRequest, messageRequest)
            try Task.checkCancellation()
            guard generation == requestGeneration else { throw CancellationError() }
            guard info.id == chatID, message.chatId == chatID, message.id == messageID else {
                throw APIError.unexpectedResponse
            }
            let cached = chat(id: info.id)
            let resolved = ChatListItem(
                id: info.id, name: info.name, avatar: info.avatar,
                lastMessageAt: cached?.lastMessageAt,
                unreadCount: cached?.unreadCount ?? 0,
                unreadMentions: cached?.unreadMentions ?? 0,
                unreadReactions: cached?.unreadReactions ?? 0,
                lastReadMessageId: cached?.lastReadMessageId,
                peerLastReadMessageId: cached?.peerLastReadMessageId,
                lastMessage: cached?.lastMessage,
                mutedUntil: cached != nil ? cached?.mutedUntil : info.mutedUntil,
                muteOverride: cached != nil ? cached?.muteOverride : info.muteOverride,
                isMuted: cached != nil ? cached?.isMuted : info.isMuted,
                archived: cached?.archived ?? false,
                kind: info.kind, peer: info.peer,
                membershipMessagePolicy: info.membershipMessagePolicy)
            return (message, resolved)
        }
    }

    func chatForNotification(_ route: PushNotificationRoute) async throws -> ChatListItem {
        let requestGeneration = generation
        do {
            let (message, chat) = try await resolveMessageLink(
                chatID: route.chatID, messageID: route.messageID)
            guard message.replyRootId == route.threadID else { throw APIError.unexpectedResponse }
            return chat
        } catch let error as APIError {
            switch error {
            case .http(status: 404, body: _), .invalidResponse(statusCode: 404):
                // A notification can outlive its message. Authorize the chat
                // independently; the timeline handles an unavailable reveal target.
                let info = try await groupInfo(chatID: route.chatID)
                try Task.checkCancellation()
                guard generation == requestGeneration else { throw CancellationError() }
                guard info.id == route.chatID else { throw APIError.unexpectedResponse }
                return notificationChatSnapshot(groupChatSnapshot(info))
            default:
                throw error
            }
        }
    }

    private func cancelRowRepairs() {
        nativeRowTask?.cancel()
        nativeRowTask = nil
        for task in rowTasks.values { task.cancel() }
        rowTasks.removeAll()
        dirtyRows.removeAll()
    }

    // Selective writes and difference pages share one account-wide revision. A list
    // pass waits for the current batch and resumes pending repairs after it finishes.
    private func scheduleNativeRows() {
        guard listDifferenceSupported == true, let historyCache, canFetchHistory,
            nativeRowTask == nil, accountListTask == nil, !dirtyRows.isEmpty
        else { return }
        let expected = generation
        let refresh = refreshGeneration
        nativeRowTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == expected, refreshGeneration == refresh { nativeRowTask = nil }
            }
            var conflicts = 0
            while !dirtyRows.isEmpty {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard generation == expected, refreshGeneration == refresh, canFetchHistory,
                    accountListTask == nil
                else { return }
                let keys = Array(
                    dirtyRows.lazy.filter {
                        self.localStateWrites[$0] == nil && self.rowTasks[$0] == nil
                    }.prefix(100))
                guard !keys.isEmpty else { return }
                dirtyRows.subtract(keys)
                do {
                    let committed = try await reconcileNativeRows(
                        keys, cache: historyCache, generation: expected, refresh: refresh)
                    guard generation == expected, refreshGeneration == refresh, !Task.isCancelled
                    else { return }
                    if committed {
                        conflicts = 0
                        updateTimelineReadStates()
                    } else {
                        conflicts += 1
                        if conflicts >= 2 {
                            // Recover from the durable cursor instead of retrying a stale
                            // selection indefinitely. New invalidations remain queued.
                            invalidateChatList()
                            return
                        }
                        dirtyRows.formUnion(keys)
                    }
                } catch {
                    guard generation == expected, refreshGeneration == refresh, !Task.isCancelled
                    else { return }
                    if case APIError.invalidToken = error {
                        await onInvalidToken()
                        return
                    }
                }
            }
        }
    }

    /// Identifier-filtered reads reconcile only rows whose membership/preview is unknown.
    private func reconcileRow(_ key: ConversationKey) {
        dirtyRows.insert(key)
        rowRevisions[key, default: 0] += 1
        listStateRevision += 1
        guard canFetchHistory, rowTasks[key] == nil else { return }
        if listDifferenceSupported == true {
            scheduleNativeRows()
            return
        }
        let requestGeneration = generation
        let currentRefresh = refreshGeneration
        rowTasks[key] = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == requestGeneration, refreshGeneration == currentRefresh {
                    rowTasks[key] = nil
                }
            }
            repeat {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard generation == requestGeneration, refreshGeneration == currentRefresh,
                    canFetchHistory
                else {
                    return
                }
                guard localStateWrites[key] == nil else { return }
                if key.threadID == nil, membershipSettingsWrites > 0 {
                    _ = try? await serializeGroupMutation(chatID: "\0membership-settings") {}
                    guard generation == requestGeneration, refreshGeneration == currentRefresh
                    else {
                        return
                    }
                }
                if listDifferenceSupported == true {
                    scheduleNativeRows()
                    return
                }
                dirtyRows.remove(key)
                let revision = rowRevisions[key, default: 0]
                do {
                    let receiptVersion = listReadReceipts.snapshot()
                    let readVersion = readStateVersion
                    let settingsRevision = membershipSettingsRevision
                    let policyRevision = membershipPolicyRevisions[key.chatID, default: 0]
                    if let threadID = key.threadID, let rootID = MessageID(threadID) {
                        let preferred =
                            membershipStates[key]?.archived
                            ?? thread(chatID: key.chatID, threadID: threadID)?.archived ?? false
                        var found: ThreadListItem?
                        for archived in [preferred, !preferred] {
                            let response = try await apiClient.listThreads(
                                query: .init(archived: archived, rootId: rootID))
                            try Task.checkCancellation()
                            found = response.threads.first { $0.conversationKey == key }
                            if found != nil { break }
                        }
                        guard generation == requestGeneration, refreshGeneration == currentRefresh
                        else { return }
                        if rowRevisions[key, default: 0] == revision, localStateWrites[key] == nil {
                            listStateRevision += 1
                            if let found {
                                let response = resolveReadSnapshot(
                                    found.readState, key: key, version: readVersion)
                                let found = found.withReadState(response)
                                install(found)
                                acceptListReadReceipt(.thread(found), version: receiptVersion)
                            } else {
                                state.threads.removeAll { $0.conversationKey == key }
                                state.archivedThreads.removeAll { $0.conversationKey == key }
                                removeCachedListRow(key)
                            }
                        } else {
                            dirtyRows.insert(key)
                        }
                    } else {
                        let preferred = chat(id: key.chatID)?.archived ?? false
                        var found: ChatListItem?
                        for archived in [preferred, !preferred] {
                            let response = try await apiClient.listChats(
                                query: .init(archived: archived, chatId: key.chatID))
                            try Task.checkCancellation()
                            found = response.chats.first { $0.id == key.chatID }
                            guard generation == requestGeneration,
                                refreshGeneration == currentRefresh
                            else { return }
                            guard membershipSettingsRevision == settingsRevision,
                                membershipSettingsWrites == 0,
                                membershipPolicyRevisions[key.chatID, default: 0] == policyRevision
                            else {
                                dirtyRows.insert(key)
                                break
                            }
                            if let settings = response.chatSettings { acceptChatSettings(settings) }
                            if found != nil { break }
                        }
                        guard generation == requestGeneration, refreshGeneration == currentRefresh
                        else { return }
                        guard membershipSettingsRevision == settingsRevision,
                            membershipSettingsWrites == 0,
                            membershipPolicyRevisions[key.chatID, default: 0] == policyRevision
                        else {
                            dirtyRows.insert(key)
                            continue
                        }
                        if rowRevisions[key, default: 0] == revision, localStateWrites[key] == nil {
                            listStateRevision += 1
                            if let found {
                                if let policy = found.membershipMessagePolicy {
                                    acceptMembershipPolicy(policy, chatID: found.id)
                                }
                                let response = resolveReadSnapshot(
                                    found.readState, key: key, version: readVersion)
                                let found = found.withReadState(response)
                                install(found)
                                acceptListReadReceipt(.chat(found), version: receiptVersion)
                            } else {
                                state.chats.removeAll { $0.id == key.chatID }
                                state.archivedChats.removeAll { $0.id == key.chatID }
                                removeCachedListRow(key)
                            }
                        } else {
                            dirtyRows.insert(key)
                        }
                    }
                    updateTimelineReadStates()
                } catch {
                    guard generation == requestGeneration, refreshGeneration == currentRefresh,
                        !Task.isCancelled
                    else { return }
                    if case APIError.invalidToken = error { await onInvalidToken() }
                }
            } while dirtyRows.contains(key) && !Task.isCancelled
        }
    }

    private func reconcileNativeRows(
        _ keys: [ConversationKey], cache: AccountHistoryCache, generation expected: Int,
        refresh: Int
    ) async throws -> Bool {
        let token = try await cache.startListPage()
        try Task.checkCancellation()
        guard generation == expected, refreshGeneration == refresh, canFetchHistory,
            keys.allSatisfy({ localStateWrites[$0] == nil })
        else { return false }
        let receiptVersion = listReadReceipts.snapshot()
        let fence = nativeListFence(staging: false)
        let revisions = keys.map { rowRevisions[$0] }
        let selection = keys.map(unreadScope)
        let entries = try await apiClient.getEntries(conversations: selection)
        let committed = try await cache.commitListEntries(
            entries, requested: Set(selection), token: token
        ) {
            [weak self] in
            guard let self else { return false }
            return self.generation == expected && self.refreshGeneration == refresh
                && self.canFetchHistory && self.nativeListFence(staging: false) == fence
                && zip(keys, revisions).allSatisfy { key, revision in
                    self.rowRevisions[key] == revision && self.localStateWrites[key] == nil
                }
        }
        guard generation == expected, refreshGeneration == refresh, !Task.isCancelled
        else { throw CancellationError() }
        guard committed == .committed else { return false }
        let raced = nativeListFence(staging: false) != fence
        listStateRevision += 1
        if !raced {
            publishListRemovals(entries.removed)
            for chat in entries.chats {
                publishNativeListRead(
                    chat.read, readVersion: fence.read, receiptVersion: receiptVersion,
                    personalRevision: entries.personalRevision)
            }
            for thread in entries.threads {
                publishNativeListRead(
                    thread.read, readVersion: fence.read, receiptVersion: receiptVersion,
                    personalRevision: entries.personalRevision, direct: thread.chatKind == .dm)
            }
        }
        try await reloadInstalledLists(generation: expected, receiptVersion: receiptVersion)
        scheduleNotificationExpiry()
        notificationPreferenceChanges.send()
        return true
    }

    private func receivePreview(_ message: MessageResponse, isNew: Bool) {
        guard !message.isThreadNotice else { return }
        let key = ConversationKey(
            chatID: message.chatId, threadID: message.replyRootId?.description)
        if key.threadID == nil, message.systemKind?.isMembership == true,
            chat(id: message.chatId)?.kind == .group
                || groupInfoByChatID[message.chatId]?.kind == .group,
            conversationMessages.hidesMembershipMessages(chatID: message.chatId)
        {
            reconcileRow(key)
            return
        }
        if deferredSyncPreviews[key]?.id == message.id {
            deferredSyncPreviews[key] = message
        }
        if isNew, !message.isDeleted,
            syncPreviewGate != .open || syncPreviewBatchAttempt != nil
        {
            if let rootID = key.threadID {
                if let preview = thread(chatID: key.chatID, threadID: rootID)?.lastReply,
                    preview.id >= message.id
                {
                    return
                }
            } else if let preview = chat(id: key.chatID)?.lastMessage, preview.id >= message.id {
                return
            }
            if deferredSyncPreviews[key].map({ $0.id <= message.id }) ?? true {
                deferredSyncPreviews[key] = message
            }
            return
        }
        rowRevisions[key, default: 0] += 1
        listStateRevision += 1
        func replaces(_ preview: MessagePreview?) -> Bool {
            guard let preview else { return isNew }
            if preview.id == message.id { return !isNew || message.isDeleted }
            return isNew && preview.id < message.id
        }
        if let rootID = key.threadID {
            if let current = thread(chatID: key.chatID, threadID: rootID) {
                if replaces(current.lastReply) {
                    install(
                        current.withActivity(
                            lastReply: message.replyPreview, replyCount: current.replyCount,
                            lastReplyAt: message.createdAt))
                }
            } else if isNew {
                reconcileRow(key)
            }
        } else {
            if let current = chat(id: key.chatID) {
                if replaces(current.lastMessage) {
                    install(current.withPreview(message.replyPreview))
                }
            } else if isNew {
                reconcileRow(key)
            }
            for item in state.threads + state.archivedThreads
            where item.chatId == message.chatId && item.threadRootMessage.id == message.id
                && replaces(item.threadRootMessage)
            {
                install(item.withActivity(root: message.replyPreview))
            }
        }
        if !conversationStateReady(chatID: key.chatID, threadID: key.threadID) {
            fallbackConversationStates(key)
        }
    }

    private func finishResumeListRefresh(succeeded: Bool) {
        guard syncPreviewGate != .open else { return }
        if succeeded || syncResumed {
            syncPreviewGate = .open
            publishDeferredSyncPreviews()
        } else {
            // A failed list refresh must not expose the replay one message at a time.
            syncPreviewGate = .waitingForReplay
        }
    }

    private func publishDeferredSyncPreviews() {
        guard syncPreviewGate == .open, syncPreviewBatchAttempt == nil else { return }
        // Keep only each conversation's newest candidate while the list projection
        // catches up. The normal ID check then rejects replay older than that projection.
        while let (_, message) = deferredSyncPreviews.popFirst() {
            guard historyCache?.accessRevoked(message.chatId) != true else { continue }
            receivePreview(deletedContentProjection(message) ?? message, isNew: true)
        }
    }

    private func invalidateChatList() {
        listStateRevision += 1
        invalidateConversationWatches()
        if listDifferenceSupported == false { dirtyLists.formUnion(ListKind.allCases) }
        if accountListRequestStarted && listDifferenceSupported != false { accountListDirty = true }
        guard invalidationTask == nil else { return }
        let requestGeneration = generation
        invalidationTask = Task { [weak self] in
            guard let self, generation == requestGeneration else { return }
            await requestAccountListSync(signal: listDifferenceSupported != false)
            if generation == requestGeneration { invalidationTask = nil }
        }
    }

    func beginMessageSyncAttempt(_ attempt: Int, socket: any RealtimeConnection) {
        endMessageSyncAttempt()
        syncConnection = (attempt, socket)
        syncMode = .pending
        syncPreviewGate = .waitingForList
        historyCache?.setSocketAttempt(attempt)
    }

    func endMessageSyncAttempt() {
        threadDiscovery.disconnect()
        historyCache?.setSocketAttempt(nil)
        syncConnection = nil
        syncMode = .disconnected
        syncResumed = false
        syncCoveredChats.removeAll()
        syncPreviewGate = .open
        syncPreviewBatchAttempt = nil
        deferredSyncPreviews.removeAll()
        installedSyncCursors.removeAll()
        resolveMessageSyncWaiters(.failure(CancellationError()))
        nextSyncRequestID = 0
        let pages = pendingSyncPages
        pendingSyncPages.removeAll()
        for page in pages.values {
            page.send.cancel()
            page.continuation.resume(throwing: CancellationError())
        }
    }

    func useLegacyRealtime() {
        syncMode = .legacy
        syncPreviewGate = .open
        publishDeferredSyncPreviews()
        resolveMessageSyncWaiters(.success(false))
    }

    func startMessageSync() async throws {
        guard syncMode == .pending, let connection = syncConnection else {
            throw MessageSyncStreamError.unexpectedFrame
        }
        syncMode = .active
        let manifest = try await historyCache?.syncManifest() ?? []
        try requireMessageSyncAttempt(connection.attempt)
        for entry in manifest {
            if let cursor = entry.cursor { installedSyncCursors[entry.chatID] = cursor }
        }
        let priority = timelines.values.lazy.filter { $0.value != nil }
            .max { $0.registration < $1.registration }?.value?.chatID
        var start = 0
        repeat {
            let end = min(start + 128, manifest.count)
            try await connection.socket.sendMessageSyncResume(
                chats: Array(manifest[start..<end]), last: end == manifest.count,
                priorityChatID: start == 0 ? priority : nil,
                threadDiscoveryChatID: end == manifest.count
                    ? threadDiscovery.prepareResume(cursors: installedSyncCursors) : nil)
            try requireMessageSyncAttempt(connection.attempt)
            start = end
        } while start < manifest.count
    }

    private func requireMessageSyncAttempt(_ attempt: Int) throws {
        try Task.checkCancellation()
        guard syncConnection?.attempt == attempt else {
            throw MessageSyncStreamError.obsoleteAttempt
        }
    }

    private func waitForMessageSync() async throws -> Bool {
        try Task.checkCancellation()
        switch syncMode {
        case .disconnected, .legacy: return false
        case .active where syncResumed: return true
        case .pending, .active: break
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { syncWaiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.syncWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func resolveMessageSyncWaiters(_ result: Result<Bool, Error>) {
        let waiters = syncWaiters
        syncWaiters.removeAll()
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    func applyMessageSync(_ event: RealtimeServerEvent, currentUserID: Int32) async throws {
        guard syncMode == .active else { throw MessageSyncStreamError.unexpectedFrame }
        switch event {
        case .messageSyncBatch(let batch):
            try await applySyncBatch(batch, currentUserID: currentUserID)
        case .messageSyncReset(let chatID, let cursor, let reason):
            try await applySyncReset(chatID: chatID, cursor: cursor, reason: reason)
        case .messageSyncRevoked(let chatID):
            installedSyncCursors.removeValue(forKey: chatID)
            syncCoveredChats.remove(chatID)
            removeGroupFromLists(chatID: chatID)
        case .threadDiscoverySnapshot(let snapshot):
            threadDiscovery.receive(snapshot, cursor: installedSyncCursors[snapshot.chatID])
        case .messageSyncPageResult(let result):
            guard let pending = pendingSyncPages[result.requestID] else { return }
            guard pending.chatID == result.chatID else {
                throw MessageSyncStreamError.unexpectedFrame
            }
            guard let page = result.page else {
                finishSyncPage(
                    result.requestID, with: .failure(APIError.http(status: 403, body: Data())))
                return
            }
            guard let at = result.at, installedSyncCursors[result.chatID] == at else {
                throw MessageSyncStreamError.checkpointMismatch
            }
            finishSyncPage(
                result.requestID,
                with: .success(
                    .init(
                        response: page, journalFloor: conversationMessages.receiveRevision, at: at))
            )
        case .messageSyncReady(let chatID, let cursor):
            guard installedSyncCursors[chatID] == cursor else {
                throw MessageSyncStreamError.checkpointMismatch
            }
            syncCoveredChats.insert(chatID)
        case .messageSyncResumed:
            guard !syncResumed else { throw MessageSyncStreamError.unexpectedFrame }
            syncResumed = true
            unreadSync.resume()
            if let socket = syncConnection?.socket { threadDiscovery.resumed(on: socket) }
            if syncPreviewGate == .waitingForReplay {
                syncPreviewGate = .open
                publishDeferredSyncPreviews()
            }
            resolveMessageSyncWaiters(.success(true))
        default:
            throw MessageSyncStreamError.unexpectedFrame
        }
    }

    private func applySyncBatch(_ batch: MessageSyncBatch, currentUserID: Int32) async throws {
        guard let attempt = syncConnection?.attempt, let historyCache else {
            throw MessageSyncStreamError.obsoleteAttempt
        }
        guard installedSyncCursors[batch.chatID] == batch.from else {
            throw MessageSyncStreamError.checkpointMismatch
        }
        syncPreviewBatchAttempt = attempt
        defer {
            if syncPreviewBatchAttempt == attempt {
                syncPreviewBatchAttempt = nil
                deferredSyncPreviews.removeAll()
            }
        }
        let cacheRevision = historyCache.revision
        var changes = batch.changes
        for index in changes.indices {
            let event: RealtimeServerEvent
            switch changes[index] {
            case .upsert(let message, let appeared):
                guard message.chatId == batch.chatID else {
                    throw MessageSyncStreamError.unexpectedFrame
                }
                let normalized = message.normalizedForRealtime(currentUserID: currentUserID)
                changes[index] = .upsert(message: normalized, appeared: appeared)
                event = appeared ? .message(normalized) : .messageUpdated(normalized)
            case .delete(let id, let root):
                event = .messagesBulkDeleted(
                    .init(
                        chatId: batch.chatID, messageIds: [id],
                        threadRootIds: root.map { [$0] }))
            }
            await applyMessageEvent(event, currentUserID: currentUserID, cache: false)
            try requireMessageSyncAttempt(attempt)
            guard historyCache.revision == cacheRevision else {
                throw MessageSyncStreamError.obsoleteAttempt
            }
        }
        let result = try await historyCache.commitSyncBatch(
            chatID: batch.chatID, from: batch.from, to: batch.to, changes: changes)
        try requireMessageSyncAttempt(attempt)
        switch result {
        case .committed:
            installedSyncCursors[batch.chatID] = batch.to
            threadDiscovery.apply(batch)
            syncPreviewBatchAttempt = nil
            publishDeferredSyncPreviews()
        case .mismatch: throw MessageSyncStreamError.checkpointMismatch
        case .stale: throw MessageSyncStreamError.obsoleteAttempt
        }
    }

    private func applySyncReset(chatID: String, cursor: String, reason: MessageSyncResetReason)
        async throws
    {
        guard let attempt = syncConnection?.attempt, let historyCache else {
            throw MessageSyncStreamError.obsoleteAttempt
        }
        let purge: Bool
        switch reason {
        case .visibilityChanged, .invalidCursor, .epochChanged: purge = true
        case .noBaseline, .expired, .tooLarge: purge = false
        }
        syncCoveredChats.remove(chatID)
        confirmedThreadRoots = confirmedThreadRoots.filter { $0.chatID != chatID }
        if syncResumed { unreadSync.invalidateChat(chatID) }
        threadDiscovery.invalidate(chatID)
        conversationMessages.changes.send(.syncHistoryInvalidated(chatID: chatID, purge: purge))
        if purge {
            membershipPolicyRevisions[chatID, default: 0] += 1
            conversationMessages.invalidateMembershipSnapshots(chatID: chatID)
            invalidateSyncPreviews(chatID)
            groupInfoRevisions[chatID, default: 0] += 1
        }
        try await historyCache.resetSyncChat(chatID: chatID, cursor: cursor, purge: purge)
        try requireMessageSyncAttempt(attempt)
        installedSyncCursors[chatID] = cursor
        guard syncResumed, foregroundActive,
            purge || !pendingSyncPages.values.contains(where: { $0.chatID == chatID })
        else { return }
        // A replacement page needs the same receive loop that handles this reset.
        Task { [weak self] in
            guard let self, self.syncConnection?.attempt == attempt else { return }
            let models = self.visibleTimelines().filter { $0.chatID == chatID }
            await withTaskGroup(of: Void.self) { group in
                for model in models { group.addTask { await model.resumeNetworkHistory() } }
                if purge, models.contains(where: { $0.threadID == nil }) {
                    group.addTask { await self.pins.load(chatID: chatID) }
                }
            }
        }
    }

    private func invalidateSyncPreviews(_ chatID: String) {
        deferredSyncPreviews = deferredSyncPreviews.filter { $0.key.chatID != chatID }
        pins.invalidate(chatID: chatID)
        for index in state.chats.indices where state.chats[index].id == chatID {
            state.chats[index] = state.chats[index].withPreview(nil, preserveActivity: true)
        }
        for index in state.archivedChats.indices where state.archivedChats[index].id == chatID {
            state.archivedChats[index] = state.archivedChats[index].withPreview(
                nil, preserveActivity: true)
        }
        let threads = (state.threads + state.archivedThreads).filter { $0.chatId == chatID }
        state.threads.removeAll { $0.chatId == chatID }
        state.archivedThreads.removeAll { $0.chatId == chatID }
        for key in rowRevisions.keys where key.chatID == chatID {
            rowRevisions[key, default: 0] += 1
        }
        invalidateChatList()
        reconcileRow(.init(chatID: chatID))
        for thread in threads { reconcileRow(thread.conversationKey) }
    }

    private func fetchSyncPage(chatID: String, query: ListMessagesQuery) async throws
        -> TimelinePage?
    {
        guard let attempt = syncConnection?.attempt, syncMode != .legacy else { return nil }
        return try await withMessageSyncDeadline {
            guard try await self.waitForMessageSync() else { return nil }
            try self.requireMessageSyncAttempt(attempt)
            return try await self.requestSyncPage(chatID: chatID, query: query, attempt: attempt)
        }
    }

    func waitForTimelineSync() async throws {
        guard syncMode == .pending || (syncMode == .active && !syncResumed) else { return }
        try await withMessageSyncDeadline { _ = try await self.waitForMessageSync() }
    }

    func canPromoteCachedTail(_ key: ConversationKey) -> Bool {
        syncResumed && historyCache?.accessRevoked(key.chatID) != true
            && (syncCoveredChats.contains(key.chatID)
                || historyCache?.hasAlignedSyncTail(key) == true)
    }

    private func withMessageSyncDeadline<T: Sendable>(
        _ operation: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw APIError.transport(URLError(.timedOut))
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    private func requestSyncPage(chatID: String, query: ListMessagesQuery, attempt: Int)
        async throws -> TimelinePage
    {
        guard let socket = syncConnection?.socket else {
            throw MessageSyncStreamError.obsoleteAttempt
        }
        try Task.checkCancellation()
        nextSyncRequestID += 1
        let id = nextSyncRequestID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let send = Task { @MainActor [weak self] in
                    do {
                        try Task.checkCancellation()
                        try await socket.sendMessageSyncPage(
                            requestID: id, chatID: chatID, query: query)
                    } catch {
                        guard let self, self.syncConnection?.attempt == attempt else { return }
                        self.finishSyncPage(id, with: .failure(error))
                    }
                }
                pendingSyncPages[id] = .init(chatID: chatID, continuation: continuation, send: send)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.syncConnection?.attempt == attempt else { return }
                self.finishSyncPage(id, with: .failure(CancellationError()))
            }
        }
    }

    private func finishSyncPage(_ id: UInt64, with result: Result<TimelinePage, Error>) {
        guard let page = pendingSyncPages.removeValue(forKey: id) else { return }
        if case .failure = result { page.send.cancel() }
        page.continuation.resume(with: result)
    }

    func reconcileTimelinesAfterResume() async {
        if !visibleTimelines().isEmpty {
            guard (try? await waitForMessageSync()) != nil else { return }
        }
        await reconcileVisibleTimelines(excluding: syncCoveredChats)
    }

    func applyRealtimeEvent(_ event: RealtimeServerEvent, currentUserID: Int32) async {
        switch event {
        case .pinAdded(let payload), .threadPinAdded(let payload):
            if historyCache?.accessRevoked(payload.chatId) == true { return }
        default: break
        }
        switch event {
        case .message, .messageUpdated, .messageDeleted, .messagesBulkDeleted: break
        default: pins.applyRealtimeEvent(event)
        }
        switch event {
        case .groupSpeakingModeChanged(let response):
            acceptGroupSpeakingMode(response)
        case .memberSpeakingModeChanged(let response):
            acceptMemberSpeakingMode(response)
        case .chatSettingsChanged(let settings):
            acceptChatSettings(settings)
        case .membershipMessagePolicyChanged(let payload):
            unreadSync.invalidateChat(payload.chatId)
            historyCache?.invalidatePolicy(chatID: payload.chatId)
            membershipPolicies.removeValue(forKey: payload.chatId)
            conversationMessages.setMembershipPolicy(
                .init(visibility: .nobody, canView: false), chatID: payload.chatId)
            membershipPolicyRevisions[payload.chatId, default: 0] += 1
            conversationMessages.invalidateMembershipSnapshots(chatID: payload.chatId)
            groupInfoRevisions[payload.chatId, default: 0] += 1
            groupInfoInvalidations.insert(payload.chatId)
            invalidateMembershipVisibility(chatID: payload.chatId)
        case .inviteJoinRequestsChanged(let chatID):
            if currentUserID == currentUserProfile?.uid {
                joinRequestInbox.requestsChanged(chatID)
            }
        case .chatMembershipChanged(let payload):
            inviteMembershipChanges.send(payload.chatId)
            unreadSync.invalidateChat(payload.chatId, restore: true)
            invalidateSendPermissions(chatID: payload.chatId)
            historyCache?.invalidatePolicy(chatID: payload.chatId)
            membershipPolicies.removeValue(forKey: payload.chatId)
            conversationMessages.setMembershipPolicy(
                .init(visibility: .nobody, canView: false), chatID: payload.chatId)
            confirmedThreadRoots.removeAll()
            membershipPolicyRevisions[payload.chatId, default: 0] += 1
            conversationMessages.invalidateMembershipSnapshots(chatID: payload.chatId)
            groupInfoRevisions[payload.chatId, default: 0] += 1
            groupRoleRevisions[payload.chatId, default: 0] &+= 1
            groupInfoByChatID.removeValue(forKey: payload.chatId)
            memberSpeakingModesByChatID.removeValue(forKey: payload.chatId)
            groupInfoInvalidations.insert(payload.chatId)
            reconcileRow(.init(chatID: payload.chatId))
            invalidateConversationWatches()
            scheduleRecovery(chatID: payload.chatId, membershipOnly: true)
        case .message, .messageUpdated, .messageDeleted, .reactionUpdated, .messagesBulkDeleted:
            await applyMessageEvent(event, currentUserID: currentUserID, cache: true)
        case .threadUpdate(let payload):
            if syncMode != .active {
                historyCache?.accept(event, fromSocket: true)
                conversationMessages.apply(event)
            } else {
                // Thread list and presentation metadata still uses the legacy event.
                conversationMessages.apply(event, persistent: false)
            }
            let key = ConversationKey(chatID: payload.chatId, threadID: payload.threadRootId)
            if payload.replyCount == 0 { confirmedThreadRoots.remove(key) }
            unreadSync.threadActivity(unreadScope(key), empty: payload.replyCount == 0)
            rowRevisions[key, default: 0] += 1
            listStateRevision += 1
            if let current = thread(chatID: key.chatID, threadID: payload.threadRootId) {
                install(
                    current.withActivity(
                        replyCount: payload.replyCount, lastReplyAt: payload.lastReplyAt))
            } else {
                reconcileRow(key)
            }
            if !conversationStateReady(chatID: key.chatID, threadID: key.threadID) {
                fallbackConversationStates(key)
            }
        case .chatArchiveStateChanged(let payload):
            unreadSync.setArchive(.init(chatId: payload.chatId), archived: payload.archived)
            if let chat = chat(id: payload.chatId) {
                applyArchiveState(to: chat, archived: payload.archived)
            }
            listStateRevision += 1
            rowRevisions[.init(chatID: payload.chatId), default: 0] += 1
            if chat(id: payload.chatId) == nil {
                reconcileRow(.init(chatID: payload.chatId))
            }
        case .notificationSettingsChanged(let payload):
            defaultsRevision += 1
            state.notificationDefaults = payload
            unreadSync.applyDefaults(payload)
            persistNotificationDefaults(payload)
            listStateRevision += 1
            notificationPreferenceChanges.send()
        case .chatNotificationSettingChanged(let payload):
            notificationRevision += 1
            notificationVersions[payload.chatId] = notificationRevision
            acceptNotificationSetting(payload)
        case .notificationExceptionsCleared(let payload):
            acceptClearedNotificationExceptions(payload)
        case .threadMembershipChanged(let payload):
            let key = ConversationKey(chatID: payload.chatId, threadID: payload.threadRootId)
            if let status = payload.status {
                applyMembership(status, key: key)
            } else {
                unreadSync.invalidate(unreadScope(key))
                membershipStates.removeValue(forKey: key)
                membershipRevision += 1
                threadSubscriptionInvalidations.send(key)
                reconcileRow(key)
            }
        case .notification(let payload):
            let display = displayPreferences.values
            let blocked =
                display.hideBlockedGroupMessages
                && display.blockedGroupUsers?.contains(payload.actorUid) == true
                && ((groupInfoByChatID[payload.chatId]?.kind ?? chat(id: payload.chatId)?.kind)
                    == .group
                    || unreadSync.value(.init(chatId: payload.chatId))?.category == .group)
            for model in visibleTimelines()
            where model.chatID == payload.chatId
                && model.threadID == payload.threadRootId?.description
            {
                model.noteActivitySource(payload)
            }
            if blocked { break }
            unreadSync.notification(payload)
            if !conversationStateReady(
                chatID: payload.chatId, threadID: payload.threadRootId?.description)
            {
                fallbackConversationStates(
                    .init(chatID: payload.chatId, threadID: payload.threadRootId?.description))
            }
            refreshVisibleActivity(
                chatID: payload.chatId, threadID: payload.threadRootId?.description,
                mentions: payload.notificationType != .reaction,
                reactions: payload.notificationType == .reaction,
                reactionMessageID: payload.notificationType == .reaction ? payload.messageId : nil)
        case .readReceiptChanged(let payload):
            applyReceiptEvent(payload, currentUserID: currentUserID)
        case .conversationReadStateChanged(let payload):
            unreadSync.personal(payload.change)
        case .friendRequestResolved, .friendshipRemoved:
            if case .friendRequestResolved(let payload) = event {
                invalidateSendPermissions(peerUID: payload.byUid)
            } else if case .friendshipRemoved(let payload) = event {
                invalidateSendPermissions(peerUID: payload.actorUid)
            }
            invalidateChatList()
            invalidateReadReceipts()
            invalidateIndividualPresence()
            socialInvalidations.send(())
        case .friendRequestReceived:
            socialInvalidations.send(())
        case .stickerPackOrderUpdated(let payload):
            stickers.receive(payload)
        case .stickerPackChanged(let payload):
            stickers.receive(payload)
        case .conversationUnread(let payload):
            acceptUnread(payload)
        case .conversationUnreadError(let payload):
            guard payload.requestId == unreadRequestID else { return }
            unreadFullRequestID = nil
            if state.mainUnread != nil { state.mainUnread = nil }
        case .conversationStates(let payload):
            acceptConversationStates(payload)
        case .conversationStatesError(let payload):
            guard payload.requestId == statesRequestID else { return }
            statesFullRequestID = nil
            fallbackConversationStates()
        case .presenceSnapshot(let snapshot):
            guard let presenceRequestID, snapshot.requestId == presenceRequestID,
                state.realtimeStatus == .connected
            else { return }
            // Snapshots are absolute: missing/unauthorized entities must not retain
            // a previous online dot or member count.
            var updated = ChatPresenceSnapshot()
            for user in snapshot.users { updated.userPresence[user.uid] = user }
            for group in snapshot.groups { updated.groupPresence[group.chatId] = group }
            presence.replace(with: updated)
        case .pong, .presenceUpdate, .pinsReordered, .pinAdded, .threadPinAdded,
            .pinRemoved, .threadPinRemoved:
            break
        case .messageSyncHello, .messageSyncBatch, .messageSyncReady, .messageSyncReset,
            .messageSyncRevoked, .messageSyncPageResult, .messageSyncResumed,
            .threadDiscoverySnapshot, .unreadSyncHello,
            .unknown:
            break
        }
    }

    private func applyMessageEvent(
        _ event: RealtimeServerEvent, currentUserID: Int32, cache: Bool
    ) async {
        guard let chatID = event.conversationChatID, historyCache?.accessRevoked(chatID) != true
        else { return }
        let cacheRevision = historyCache?.revision
        let requestGeneration = generation
        let attempt = syncConnection?.attempt
        func isCurrent() -> Bool {
            generation == requestGeneration && historyCache?.revision == cacheRevision
                && (cache || syncConnection?.attempt == attempt)
                && historyCache?.accessRevoked(chatID) != true
        }
        switch event {
        case .message(let message), .messageUpdated(let message), .messageDeleted(let message):
            let normalized =
                cache ? message.normalizedForRealtime(currentUserID: currentUserID) : message
            let deletion: Bool
            if case .messageDeleted = event {
                deletion = true
            } else {
                deletion = normalized.isDeleted
            }
            if deletion {
                discardDeletedReadTargets(chatID: chatID, ids: [normalized.id])
                unreadSync.delete(
                    .init(chatId: chatID, threadId: normalized.replyRootId.flatMap(MessageID.init)),
                    ids: [normalized.id])
            } else {
                // MessageSync owns message events on a confirmed message stream.
                // Replay events can already be reflected in the HTTP snapshot.
                if !cache || syncMode != .active {
                    let appeared: Bool
                    if case .message = event { appeared = true } else { appeared = false }
                    unreadSync.message(
                        normalized, appeared: appeared, replay: !cache && !syncResumed,
                        memberVisible: !conversationMessages.hidesMembershipMessages(
                            chatID: chatID),
                        uid: currentUserID,
                        suppressAttention: displayPreferences.values.hideBlockedGroupMessages
                            && displayPreferences.values.blockedGroupUsers?.contains(
                                normalized.sender.uid) == true
                    )
                }
            }
            let disposition =
                deletion
                ? await outgoingQueue.acceptDeletion(normalized, cacheHistory: cache)
                : await outgoingQueue.acceptAcknowledgement(normalized, cacheHistory: cache)
            guard isCurrent(), disposition == .unrelated else { return }
            switch event {
            case .message:
                if cache { historyCache?.accept(.message(normalized), fromSocket: true) }
                applyMessageCreation(normalized, currentUserID: currentUserID)
            case .messageUpdated:
                if cache { historyCache?.accept(.messageUpdated(normalized), fromSocket: true) }
                applyMessageUpdate(normalized)
            default:
                if cache { historyCache?.accept(.messageDeleted(normalized), fromSocket: true) }
                applyMessageDeletion(normalized)
            }
        case .reactionUpdated(let payload):
            let normalized = RealtimeServerEvent.reactionUpdated(
                ReactionUpdatePayload(
                    messageId: payload.messageId, chatId: chatID,
                    reactions: payload.reactions.map {
                        $0.normalizedForRealtime(currentUserID: currentUserID)
                    }))
            if cache { historyCache?.accept(normalized, fromSocket: true) }
            conversationMessages.apply(normalized)
        case .messagesBulkDeleted(let payload):
            let ids = Set(payload.messageIds)
            if !confirmedThreadRoots.isEmpty {
                for id in ids {
                    confirmedThreadRoots.remove(.init(chatID: chatID, threadID: id.description))
                }
            }
            // Sync deletes carry exactly one scope. A nil root means main, not
            // an unscoped legacy bulk notification.
            if cache {
                unreadSync.bulkDelete(payload)
            } else {
                unreadSync.delete(
                    .init(chatId: chatID, threadId: payload.threadRootIds?.first), ids: ids)
            }
            discardDeletedReadTargets(chatID: chatID, ids: ids)
            for audio in outgoingQueue.acknowledgedPendingAudioMessages
            where audio.chatId == chatID && ids.contains(audio.id) {
                _ = await outgoingQueue.acceptDeletion(audio, cacheHistory: cache)
                guard isCurrent() else { return }
            }
            drafts.redactReplyTargets(ids, chatID: chatID)
            if cache { historyCache?.accept(event, fromSocket: true) }
            pins.applyRealtimeEvent(event)
            conversationMessages.apply(event)
            applyDeletedPreviews(
                chatID: chatID, ids: ids,
                roots: cache ? payload.threadRootIds : (payload.threadRootIds ?? []),
                includesMain: cache || payload.threadRootIds == nil,
                complete: payload.complete != false)
            if cache && syncMode != .active && payload.complete != false {
                scheduleRecovery(chatID: chatID)
            }
        default:
            break
        }
    }

    private func applyDeletedPreviews(
        chatID: String, ids: Set<MessageID>, roots: [MessageID]?, includesMain: Bool, complete: Bool
    ) {
        let main = chat(id: chatID)
        let replacesMain = main?.lastMessage.map { ids.contains($0.id) } == true
        if replacesMain, let main, let preview = main.lastMessage {
            install(main.withPreview(preview.redactedForDeletion()))
        }
        // Partial cleanup frames redact immediately; the final frame supplies
        // the complete affected root set, possibly with no message IDs.
        if complete && includesMain && (replacesMain || ids.isEmpty || unreadSync.mode != .active) {
            reconcileRow(.init(chatID: chatID))
        }
        let affected = roots.map { Set($0) }
        for item in [state.threads, state.archivedThreads].joined() where item.chatId == chatID {
            let root = item.threadRootMessage
            let deletedRoot = ids.contains(root.id)
            let deletedReply = item.lastReply.map { ids.contains($0.id) } == true
            if deletedRoot || deletedReply {
                install(
                    item.withActivity(
                        root: deletedRoot ? root.redactedForDeletion() : root,
                        lastReply: deletedReply
                            ? item.lastReply?.redactedForDeletion() : item.lastReply))
            }
            // Only old bulk events without scope information need the loaded-list fallback.
            guard complete, deletedRoot || deletedReply || (affected?.contains(root.id) ?? true)
            else { continue }
            reconcileRow(item.conversationKey)
            if !includesMain, root.isDeleted, main?.lastReadMessageId == root.id {
                // Removing the last reply can also hide a previously recalled root.
                unreadSync.invalidate(.init(chatId: chatID))
                reconcileRow(.init(chatID: chatID))
            }
        }
    }

    func previewLinks(chatID: String, urls: [String]) async throws -> [MessageLinkPreview] {
        let requestGeneration = generation
        let previews = try await apiClient.previewLinks(chatID: chatID, urls: urls)
        guard generation == requestGeneration else { throw CancellationError() }
        return previews
    }

    func updateMessage(
        _ message: MessageResponse, text: String, attachmentIDs: [String]? = nil,
        metadata: MessageMetadataInput? = nil
    ) async -> Bool {
        // A partial record cannot supply the complete selection required by the server.
        // Refuse the edit rather than unlink attachments whose IDs are not loaded.
        guard !message.hasAttachments || !message.attachments.isEmpty else { return false }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= MessageTextPolicy.maximumBytes else {
            messageUpdateError = AppLanguage.localized("Message text exceeds the 64 KiB limit.")
            return false
        }
        guard !conversationMessages.deletedMessageIDs(chatID: message.chatId).contains(message.id)
        else { return false }
        let selectedAttachmentIDs = attachmentIDs ?? message.attachments.map(\.id)
        let attachments: [AttachmentResponse]
        if let attachmentIDs {
            let byID = Dictionary(
                uniqueKeysWithValues: message.attachments.lazy.map { ($0.id, $0) })
            attachments = attachmentIDs.compactMap { byID[$0] }
        } else {
            attachments = message.attachments
        }
        guard !message.isDeleted, !text.isEmpty || !attachments.isEmpty,
            text != message.message?.trimmingCharacters(in: .whitespacesAndNewlines)
                || attachments != message.attachments || metadata != nil
        else {
            return false
        }
        let requestGeneration = generation
        messageUpdateError = nil
        var appliedOptimistically = false
        do {
            try await requireSpeakingPermission(
                chatID: message.chatId, threadID: message.replyRootId?.description)
            guard generation == requestGeneration,
                !conversationMessages.deletedMessageIDs(chatID: message.chatId).contains(message.id)
            else { return false }
            let mentionsEveryone =
                message.messageType == .text
                && (message.metadata?.mentionsEveryone == true
                    || canMentionEveryone(
                        chatID: message.chatId, threadID: message.replyRootId?.description))
                && !EveryoneMention.ranges(in: text).isEmpty
            var optimistic = message.replacingMessageText(text, mentionsEveryone: mentionsEveryone)
            if attachmentIDs != nil { optimistic = optimistic.replacingAttachments(attachments) }
            conversationMessages.apply(.messageUpdated(optimistic), persistent: false)
            pins.applyRealtimeEvent(.messageUpdated(optimistic))
            appliedOptimistically = true
            let updated = try await apiClient.updateMessage(
                chatID: message.chatId, messageID: message.id,
                body: .init(message: text, attachmentIds: selectedAttachmentIDs, metadata: metadata)
            )
            guard generation == requestGeneration,
                !conversationMessages.deletedMessageIDs(chatID: message.chatId).contains(message.id)
            else { return false }
            drafts.refreshReplyTarget(updated)
            historyCache?.accept(.messageUpdated(updated), fromSocket: false)
            unreadSync.invalidate(
                .init(chatId: updated.chatId, threadId: updated.replyRootId.flatMap(MessageID.init))
            )
            conversationMessages.apply(.messageUpdated(updated))
            pins.applyRealtimeEvent(.messageUpdated(updated))
            receivePreview(updated, isNew: false)
            if unreadSync.mode != .active,
                !conversationStateReady(
                    chatID: updated.chatId, threadID: updated.replyRootId?.description)
            {
                reconcileRow(
                    .init(chatID: updated.chatId, threadID: updated.replyRootId?.description))
            }
            return true
        } catch {
            guard generation == requestGeneration else { return false }
            acceptGroupChatWriteRejection(error)
            if appliedOptimistically,
                !conversationMessages.deletedMessageIDs(chatID: message.chatId).contains(message.id)
            {
                conversationMessages.apply(.messageUpdated(message), persistent: false)
                pins.applyRealtimeEvent(.messageUpdated(message))
            }
            if (error as? APIError)?.isMessageTooLarge == true {
                messageUpdateError = AppLanguage.localized("Message text exceeds the 64 KiB limit.")
            } else if (error as? APIError)?.isGroupChatWriteRestricted == true {
                messageUpdateError =
                    SpeakingWriteError.groupChatWriteRestricted.localizedDescription
            } else if let mode = (error as? APIError)?.speakingRestriction {
                messageUpdateError = mode.restrictionExplanation
            } else if let error = error as? SpeakingWriteError {
                messageUpdateError = error.localizedDescription
            }
            if case APIError.invalidToken = error { await onInvalidToken() }
            return false
        }
    }

    func deleteMessage(_ message: MessageResponse) async -> Bool {
        guard !message.isDeleted, message.messageType != .system,
            deletingMessageIDs.insert(message.id).inserted
        else { return false }
        let requestGeneration = generation
        defer { if generation == requestGeneration { deletingMessageIDs.remove(message.id) } }
        do {
            try requireGroupChatWritePermission(chatID: message.chatId)
            try await apiClient.deleteMessage(chatID: message.chatId, messageID: message.id)
            guard generation == requestGeneration else { return false }
            // Commit redaction only after server acceptance: deleted IDs are
            // tombstoned throughout the shared cache and cannot safely roll back.
            let disposition = await outgoingQueue.acceptDeletion(message.redactedForDeletion())
            guard generation == requestGeneration else { return false }
            if disposition == .unrelated {
                historyCache?.accept(.messageDeleted(message), fromSocket: false)
                unreadSync.delete(
                    .init(
                        chatId: message.chatId,
                        threadId: message.replyRootId.flatMap(MessageID.init)),
                    ids: [message.id])
                applyMessageDeletion(message)
            }
            return true
        } catch {
            guard generation == requestGeneration else { return false }
            acceptGroupChatWriteRejection(error)
            if case APIError.invalidToken = error { await onInvalidToken() }
            return false
        }
    }

    /// Applies only IDs explicitly confirmed by the atomic server operation.
    func bulkRecallMessages(_ messages: [MessageResponse]) async throws -> Set<MessageID> {
        guard let first = messages.first, messages.count <= 100,
            Set(messages.map(\.id)).count == messages.count,
            messages.allSatisfy({
                $0.chatId == first.chatId && !$0.isDeleted && $0.messageType != .system
                    && !deletingMessageIDs.contains($0.id)
            })
        else { throw APIError.unavailable }
        let requestGeneration = generation
        let ids = Set(messages.map(\.id))
        try requireGroupChatWritePermission(chatID: first.chatId)
        deletingMessageIDs.formUnion(ids)
        defer {
            if generation == requestGeneration { deletingMessageIDs.subtract(ids) }
        }
        let payload = try await performGroupRequest(generation: requestGeneration) {
            try await apiClient.bulkDeleteMessages(
                chatID: first.chatId, body: .init(messageIds: messages.map(\.id)))
        }
        guard payload.chatId == first.chatId, Set(payload.messageIds).isSubset(of: ids),
            let uid = currentUserProfile?.uid
        else { throw APIError.unavailable }
        // Reuse the websocket reconciliation path so pins, reply previews and all
        // mounted root/thread timelines observe the same authoritative tombstones.
        await applyRealtimeEvent(.messagesBulkDeleted(payload), currentUserID: uid)
        return Set(payload.messageIds)
    }

    func setRealtimeStatus(_ status: RealtimeConnectionStatus) {
        guard state.realtimeStatus != status else { return }
        AppDiagnostics.shared.record(.realtime, "status=\(status)")
        state.realtimeStatus = status
        joinRequestInbox.setConnected(status == .connected)
        if status != .connected {
            clearPresence()
            clearConversationWatches()
            state.conversationUnreadSummaries.removeAll()
            membershipStates.removeAll()
            membershipRevision += 1
            groupInfoInvalidations.formUnion(groupInfoByChatID.keys)
            confirmedThreadRoots.removeAll()
        }
        if status == .connected { refreshListReadReceipts(clear: true) }
        if status == .connected {
            Task {
                await refreshGroupChatWriteRestriction()
                try? await loadNotificationDefaults()
            }
        }
        for model in visibleTimelines() { model.setRealtimeStatus(status) }
    }

    func setPresenceScope(_ scope: PresenceScope, for id: UUID) {
        guard presenceConsumers[id] != scope else { return }
        presenceConsumers[id] = scope
        updatePresenceScope()
    }

    func removePresenceScope(for id: UUID) {
        guard presenceConsumers.removeValue(forKey: id) != nil else { return }
        updatePresenceScope()
    }

    private func updatePresenceScope() {
        let scope = PresenceScope.combined(presenceConsumers.values)
        guard scope != presenceScope else { return }
        presenceRequestID = nil
        ScrollPerformanceTrace.event(
            "Presence.ScopeChanged", count: scope.userIDs.count + scope.chatIDs.count)
        presenceScope = scope
        presenceScopeChanges.send(())
    }

    let privacyOverridesChanged = PassthroughSubject<PrivacyExceptionKind, Never>()

    func privacyExceptions(kind: PrivacyExceptionKind) async throws -> PrivacyExceptionsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.privacyExceptions(kind: kind)
        }
    }

    func privacyFriends() async throws -> PrivacyFriendsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.privacyFriends()
        }
    }

    func clearPrivacyExceptions(kind: PrivacyExceptionKind) async throws {
        let requestGeneration = generation
        try await performGroupRequest(generation: requestGeneration) {
            try await apiClient.clearPrivacyExceptions(kind: kind)
            guard generation == requestGeneration else { throw CancellationError() }
            switch kind {
            case .presence: invalidateIndividualPresence()
            case .readReceipts: invalidateReadReceipts()
            }
            privacyOverridesChanged.send(kind)
        }
    }

    func presenceSettings() async throws -> PresenceSettingsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.presenceSettings()
        }
    }

    func updatePresenceSettings(visibility: PresenceVisibility) async throws
        -> PresenceSettingsResponse
    {
        let requestGeneration = generation
        return try await performGroupRequest(generation: requestGeneration) {
            let settings = try await apiClient.updatePresenceSettings(visibility: visibility)
            guard generation == requestGeneration else { throw CancellationError() }
            // A committed privacy change invalidates cached individual status even
            // if its settings view has since been dismissed or cancelled.
            invalidateIndividualPresence()
            return settings
        }
    }

    func friendPresenceSettings(peerUID: Int32) async throws -> FriendPresenceSettingsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.friendPresenceSettings(peerUID: peerUID)
        }
    }

    func updateFriendPresenceSettings(peerUID: Int32, override: FriendPresenceOverride)
        async throws -> FriendPresenceSettingsResponse
    {
        let requestGeneration = generation
        return try await performGroupRequest(generation: requestGeneration) {
            let settings = try await apiClient.updateFriendPresenceSettings(
                peerUID: peerUID, override: override)
            guard generation == requestGeneration else { throw CancellationError() }
            invalidateIndividualPresence()
            privacyOverridesChanged.send(.presence)
            return settings
        }
    }

    func readReceipt(chatID: String, threadID: MessageID?) async throws -> ReadReceiptResponse {
        let receiptVersion = listReadReceipts.snapshot()
        let response = try await performGroupRequest(generation: generation) {
            try await apiClient.readReceipt(chatID: chatID, threadID: threadID)
        }
        let key = ConversationKey(chatID: chatID, threadID: threadID?.description)
        let changed = listReadReceipts.values[key] != response.lastReadMessageId
        if listReadReceipts.acceptIfKnown(
            response.lastReadMessageId, for: key, version: receiptVersion), changed
        {
            historyCache?.submit(required: true) { store, epoch in
                try await store.cacheListReceipt(response.lastReadMessageId, for: key, epoch: epoch)
            }
        }
        return response
    }

    func readReceiptSettings() async throws -> ReadReceiptSettingsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.readReceiptSettings()
        }
    }

    func updateReadReceiptSettings(visibility: ReadReceiptVisibility) async throws
        -> ReadReceiptSettingsResponse
    {
        let requestGeneration = generation
        return try await performGroupRequest(generation: requestGeneration) {
            let settings = try await apiClient.updateReadReceiptSettings(visibility: visibility)
            guard generation == requestGeneration else { throw CancellationError() }
            // Invalidation belongs to the committed write, not the settings view's lifetime.
            invalidateReadReceipts()
            return settings
        }
    }

    func friendReadReceiptSettings(peerUID: Int32) async throws
        -> FriendReadReceiptSettingsResponse
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.friendReadReceiptSettings(peerUID: peerUID)
        }
    }

    func updateFriendReadReceiptSettings(peerUID: Int32, override: FriendReadReceiptOverride)
        async throws -> FriendReadReceiptSettingsResponse
    {
        let requestGeneration = generation
        return try await performGroupRequest(generation: requestGeneration) {
            let settings = try await apiClient.updateFriendReadReceiptSettings(
                peerUID: peerUID, override: override)
            guard generation == requestGeneration else { throw CancellationError() }
            invalidateReadReceipts(peerUID: peerUID)
            privacyOverridesChanged.send(.readReceipts)
            return settings
        }
    }

    let socialInvalidations = PassthroughSubject<Void, Never>()

    private struct ProfileKey: Hashable {
        let uid: Int32
        let groupID: String?
    }
    private var profileRequests: [ProfileKey: Task<ProfileDetails, Error>] = [:]
    private(set) var cachedProfiles: [Int32: ProfileDetails] = [:]

    private func resetProfileRequests() {
        cachedProfiles.removeAll()
        for request in profileRequests.values { request.cancel() }
        profileRequests.removeAll()
    }

    func profileDetails(uid: Int32, groupID: String?) async throws -> ProfileDetails {
        let key = ProfileKey(uid: uid, groupID: groupID)
        let session = generation
        if let request = profileRequests[key] { return try await request.value }
        let request = Task {
            defer { if session == generation && !Task.isCancelled { profileRequests[key] = nil } }
            let details = try await performGroupRequest(generation: session) {
                try await apiClient.profileDetails(uid: uid, groupID: groupID)
            }
            guard details.member.uid == uid else { throw APIError.unexpectedResponse }
            // Membership and shared groups must be authorized again on every presentation.
            if cachedProfiles.count >= 64, let first = cachedProfiles.keys.first {
                cachedProfiles[first] = nil
            }
            cachedProfiles[uid] = ProfileDetails(member: details.member, forum: details.forum)
            return details
        }
        profileRequests[key] = request
        return try await request.value
    }

    func commonGroups(uid: Int32, after: String?) async throws -> SocialGroupsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.commonGroups(uid: uid, after: after)
        }
    }

    func searchUsers(query: String) async throws -> SearchUsersResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.searchUsers(query: query)
        }
    }

    func searchJoinedGroups(query: String, after: String?) async throws -> SocialGroupsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.searchJoinedGroups(query: query, after: after)
        }
    }

    func friendAddInfo(uid: Int32) async throws -> FriendVerificationSettings {
        try await performGroupRequest(generation: generation) {
            try await apiClient.friendAddInfo(uid: uid)
        }
    }

    func friendVerificationSettings() async throws -> FriendVerificationSettings {
        try await performGroupRequest(generation: generation) {
            try await apiClient.friendVerificationSettings()
        }
    }

    func updateFriendVerificationSettings(_ settings: FriendVerificationSettings) async throws
        -> FriendVerificationSettings
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.updateFriendVerificationSettings(settings)
        }
    }

    func listFriendRequests(archived: Bool) async throws -> FriendRequestsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.listFriendRequests(archived: archived)
        }
    }

    func createFriendRequest(toUID: Int32, message: String?) async throws -> FriendRequest {
        let requestGeneration = generation
        return try await performGroupRequest(generation: requestGeneration) {
            let result = try await apiClient.createFriendRequest(toUID: toUID, message: message)
            guard generation == requestGeneration else { throw CancellationError() }
            invalidateReadReceipts(peerUID: toUID)
            invalidateIndividualPresence()
            invalidateChatList()
            socialInvalidations.send(())
            return result
        }
    }

    func decideFriendRequest(id: String, decision: FriendRequestDecision) async throws {
        let requestGeneration = generation
        try await performGroupRequest(generation: requestGeneration) {
            try await apiClient.decideFriendRequest(id: id, decision: decision)
            guard generation == requestGeneration else { throw CancellationError() }
            invalidateReadReceipts()
            invalidateIndividualPresence()
            invalidateChatList()
            socialInvalidations.send(())
        }
    }

    func setHideBlockedGroupMessages(_ enabled: Bool, for uid: Int32) {
        guard currentUserProfile?.uid == uid else { return }
        displayPreferences.setHideBlockedGroupMessages(enabled, for: uid)
        blockListRefreshFailed = false
        if enabled { refreshBlockedGroupUsers() }
    }

    func refreshBlockedGroupUsers() {
        guard displayPreferences.values.hideBlockedGroupMessages, canFetchHistory,
            let uid = currentUserProfile?.uid, blockListRequest == nil
        else { return }
        Task { [weak self] in
            guard let self, currentUserProfile?.uid == uid, blockListRequest == nil else { return }
            _ = try? await blockedUsers()
        }
    }

    func blockedUsers() async throws -> BlockedUsersResponse {
        let request = UUID()
        let uid = currentUserProfile?.uid
        blockListRequest = request
        pendingBlockChanges.removeAll()
        defer {
            if blockListRequest == request {
                blockListRequest = nil
                pendingBlockChanges.removeAll()
            }
        }
        do {
            let result = try await performGroupRequest(generation: generation) {
                try await apiClient.blockedUsers()
            }
            if request == blockListRequest, let uid, currentUserProfile?.uid == uid {
                var ids = Set(result.blocks.map(\.id))
                // A block/unblock can be confirmed while this snapshot is in flight.
                for (peer, blocked) in pendingBlockChanges {
                    if blocked { ids.insert(peer) } else { ids.remove(peer) }
                }
                displayPreferences.installBlockedUsers(ids, for: uid)
                blockListRefreshFailed = false
            }
            return result
        } catch {
            if request == blockListRequest, uid == currentUserProfile?.uid {
                blockListRefreshFailed = true
            }
            throw error
        }
    }

    /// A directory or relationship may reference an archived chat absent from the visible list.
    func socialChat(id: String) async throws -> ChatListItem {
        let info = try await groupInfo(chatID: id)
        guard info.id == id else { throw APIError.unexpectedResponse }
        return chat(id: id)
            ?? ChatListItem(
                id: id, name: info.name, avatar: info.avatar, unreadCount: 0,
                mutedUntil: info.mutedUntil, muteOverride: info.muteOverride, isMuted: info.isMuted,
                archived: false, kind: info.kind, peer: info.peer,
                membershipMessagePolicy: info.membershipMessagePolicy)
    }

    func friendRelationship(peerUID: Int32) async throws -> FriendRelationshipResponse {
        let response = try await performGroupRequest(generation: generation) {
            try await apiClient.friendRelationship(peerUID: peerUID)
        }
        guard response.peerUid == peerUID else { throw APIError.unexpectedResponse }
        return response
    }

    func removeFriend(peerUID: Int32) async throws {
        let requestGeneration = generation
        try await performGroupRequest(generation: requestGeneration) {
            try await apiClient.removeFriend(peerUID: peerUID)
            guard generation == requestGeneration else { throw CancellationError() }
            invalidateSendPermissions(peerUID: peerUID)
            invalidateReadReceipts(peerUID: peerUID)
            invalidateIndividualPresence()
            invalidateChatList()
            socialInvalidations.send(())
        }
    }

    func setUserBlocked(peerUID: Int32, blocked: Bool) async throws {
        let requestGeneration = generation
        try await performGroupRequest(generation: requestGeneration) {
            if blocked {
                try await apiClient.blockUser(uid: peerUID)
            } else {
                try await apiClient.unblockUser(uid: peerUID)
            }
            guard generation == requestGeneration else { throw CancellationError() }
            if blockListRequest != nil { pendingBlockChanges[peerUID] = blocked }
            if let uid = currentUserProfile?.uid,
                var ids = displayPreferences.values.blockedGroupUsers
            {
                if blocked { ids.insert(peerUID) } else { ids.remove(peerUID) }
                displayPreferences.installBlockedUsers(ids, for: uid)
            }
            invalidateSendPermissions(peerUID: peerUID)
            invalidateReadReceipts(peerUID: peerUID)
            invalidateIndividualPresence()
            invalidateChatList()
            socialInvalidations.send(())
        }
    }

    let presencePrivacyInvalidations = PassthroughSubject<Void, Never>()

    private func invalidateIndividualPresence() {
        // Fence old snapshots immediately; the new watch keeps group counts visible.
        presenceRequestID = nil
        if !presence.snapshot.userPresence.isEmpty {
            var updated = presence.snapshot
            updated.userPresence.removeAll()
            presence.replace(with: updated)
        }
        presencePrivacyInvalidations.send(())
    }

    /// Prune at coalesced watch publication, not during transient SwiftUI
    /// unmount/remount callbacks. Overlapping status stays visible while loading.
    func beginPresenceRequest(_ requestID: UInt64) {
        let scope = presenceScope
        presenceRequestID = requestID
        // A watch refresh is not an offline transition. Retain overlapping IDs
        // while loading, but remove data whose UI consumer left the scope.
        let users = Set(scope.userIDs)
        let groups = Set(scope.chatIDs)
        let current = presence.snapshot
        var updated = current
        for uid in current.userPresence.keys where !users.contains(uid) {
            updated.userPresence.removeValue(forKey: uid)
        }
        for chatID in current.groupPresence.keys where !groups.contains(chatID) {
            updated.groupPresence.removeValue(forKey: chatID)
        }
        if updated.userPresence.count != current.userPresence.count
            || updated.groupPresence.count != current.groupPresence.count
        {
            presence.replace(with: updated)
        }
    }

    func isCurrentPresenceRequest(_ requestID: UInt64) -> Bool {
        presenceRequestID == requestID
    }

    func clearPresence() {
        presenceRequestID = nil
        presence.replace(with: ChatPresenceSnapshot())
    }

    func registerTimeline(_ model: ConversationTimelineModel) {
        timelineRegistration &+= 1
        timelines[ObjectIdentifier(model)] = WeakTimeline(
            value: model, registration: timelineRegistration)
        updateThreadDiscoveryScope()
        model.setRealtimeStatus(state.realtimeStatus)
        updateReadState(for: model)
        updateConversationStateScope()
    }

    func unregisterTimeline(_ model: ConversationTimelineModel) {
        timelines.removeValue(forKey: ObjectIdentifier(model))
        updateThreadDiscoveryScope()
        updateConversationStateScope()
    }

    /// The live list is a second consumer of the same watch. Pushing one of its
    /// threads must not replace the list by an empty scroll view underneath it.
    func setThreadBrowserVisible(_ visible: Bool, chatID: String) {
        guard visible || activeThreadBrowser == chatID else { return }
        activeThreadBrowser = visible ? chatID : nil
        updateThreadDiscoveryScope()
    }

    private func updateThreadDiscoveryScope() {
        if let activeThreadBrowser, historyCache?.accessRevoked(activeThreadBrowser) != true {
            threadDiscovery.watch(activeThreadBrowser)
            return
        }
        let model = timelines.values.lazy.filter { $0.value != nil }
            .max { $0.registration < $1.registration }?.value
        guard let model, model.threadID == nil, model.isGroupChat,
            historyCache?.accessRevoked(model.chatID) != true
        else {
            threadDiscovery.watch(nil)
            return
        }
        threadDiscovery.watch(model.chatID)
    }

    /// A committed sharing-policy change revokes cached receipts before refetching.
    func invalidateReadReceipts(peerUID: Int32? = nil) {
        // Clear every cached scope conservatively: a thread-only list may not
        // contain the peer profile needed to safely narrow a policy change.
        refreshListReadReceipts(clear: true)
        for model in visibleTimelines() {
            // A notification can open a conversation not present in the cached lists.
            if let peerUID, let modelPeerUID = chat(id: model.chatID)?.peer?.uid,
                modelPeerUID != peerUID
            {
                continue
            }
            model.refreshReadReceipt(clear: true)
        }
    }

    private func acceptListReadReceipt(_ item: ConversationListItem, version: Int) {
        let value: MessageID?
        switch item {
        case .chat(let chat):
            guard chat.kind == .dm else { return }
            value = chat.peerLastReadMessageId
        case .thread(let thread):
            guard thread.chatKind == .dm else { return }
            value = thread.peerLastReadMessageId
        }
        if !listReadReceipts.accept(value, for: item.id, version: version) {
            // A new row can arrive from a list request begun before revocation.
            // Keep its preview, but authorize its receipt with a fresh scoped read.
            refreshListReadReceipts(chatID: item.id.chatID, threadID: item.id.threadID)
        }
    }

    private func applyReceiptEvent(_ payload: ReadReceiptChangedPayload, currentUserID: Int32) {
        guard historyCache?.accessRevoked(payload.chatId) != true else { return }
        let clear = payload.privacyChanged == true || payload.readerUid == nil
        guard clear || payload.readerUid != currentUserID else { return }
        let root = payload.threadRootId?.description
        if unreadSync.mode == .active, !clear,
            let cursor = payload.peerLastReadMessageId, let revision = payload.personalRevision
        {
            let key = ConversationKey(chatID: payload.chatId, threadID: root)
            if knownChatKind(chatID: key.chatID) == .group { return }
            guard unreadSync.acceptReceipt(revision, at: unreadScope(key)) else { return }
            let version = listReadReceipts.snapshot()
            acceptNativeListReceipt(cursor, key: key, version: version, fromEvent: true)
            historyCache?.submit(required: true) { store, epoch in
                try await store.cacheListReceipt(cursor, for: key, epoch: epoch)
            }
        } else {
            refreshListReadReceipts(chatID: payload.chatId, threadID: root, clear: clear)
            for model in visibleTimelines() where model.chatID == payload.chatId {
                if clear {
                    model.refreshReadReceipt(clear: true)
                } else {
                    model.readReceiptChanged(payload)
                }
            }
        }
    }

    private func acceptNativeListReceipt(
        _ value: MessageID?, key: ConversationKey, version: Int, personalRevision: Int64? = nil,
        knownOnly: Bool = false, fromEvent: Bool = false
    ) {
        if !fromEvent, unreadSync.mode == .active {
            let scope = unreadScope(key)
            guard version >= listReadReceipts.currentVersion(for: key) else { return }
            if let personalRevision {
                guard unreadSync.acceptReceipt(personalRevision, at: scope, absolute: true) else {
                    return
                }
            } else if unreadSync.hasReceiptRevision(at: scope) {
                // A cache row carries no revision and can predate a live receipt.
                return
            }
        }
        let models = visibleTimelines().filter {
            $0.chatID == key.chatID && (key.threadID == nil || $0.threadID == key.threadID)
        }
        let accepted =
            if knownOnly && models.isEmpty {
                listReadReceipts.acceptIfKnown(value, for: key, version: version)
            } else {
                listReadReceipts.accept(value, for: key, version: version)
            }
        guard accepted else { return }
        for model in models { model.applyListReadReceipt(value, threadID: key.threadID) }
    }

    private func refreshListReadReceipts(
        chatID: String? = nil, threadID: String? = nil, clear: Bool = false
    ) {
        if clear {
            historyCache?.submit(required: true) { store, epoch in
                try await store.clearCachedListReceipts(epoch: epoch)
            }
        }
        listReadReceipts.refresh(chatID: chatID, threadID: threadID, clear: clear) {
            [weak self] key in
            guard let self else { throw CancellationError() }
            return try await readReceipt(
                chatID: key.chatID, threadID: key.threadID.flatMap(MessageID.init)
            ).lastReadMessageId
        }
    }

    private func updateReadState(for model: ConversationTimelineModel) {
        let key = ConversationKey(chatID: model.chatID, threadID: model.threadID)
        if let cached = unreadSync.value(unreadScope(key))?.readState ?? conversationReadStates[key]
        {
            model.updateReadState(
                unreadCount: cached.unreadCount, lastReadMessageID: cached.lastReadMessageId)
            model.updateUnreadActivityState(
                unreadMentions: cached.unreadMentions, unreadReactions: cached.unreadReactions)
            return
        }
        if let threadID = model.threadID,
            let thread = thread(chatID: model.chatID, threadID: threadID)
        {
            model.updateReadState(
                unreadCount: thread.unreadCount, lastReadMessageID: thread.lastReadMessageId)
            model.updateUnreadActivityState(
                unreadMentions: thread.unreadMentions, unreadReactions: thread.unreadReactions)
        } else if model.threadID == nil, let chat = chat(id: model.chatID) {
            model.updateReadState(
                unreadCount: chat.unreadCount, lastReadMessageID: chat.lastReadMessageId)
            model.updateUnreadActivityState(
                unreadMentions: chat.unreadMentions, unreadReactions: chat.unreadReactions)
        }
    }

    private func updateTimelineReadStates() {
        for model in visibleTimelines() { updateReadState(for: model) }
    }

    func reconcileVisibleTimelines(excluding covered: Set<String> = []) async {
        if foregroundActive { outgoingQueue.resynchronizePublications() }
        guard canFetchHistory else { return }
        let models = visibleTimelines()
        let requestGeneration = generation
        await withTaskGroup(of: Void.self) { group in
            for model in models where !covered.contains(model.chatID) || !model.hasCurrentSyncTail {
                group.addTask { await model.reconcileAfterReconnect() }
            }
        }
        guard generation == requestGeneration, canFetchHistory else { return }
        let groupIDs = Set(groupInfoByChatID.keys).union(
            models.filter(\.isGroupChat).map(\.chatID))
        await withTaskGroup(of: Void.self) { group in
            let activeChatIDs = Set(models.filter { $0.threadID == nil }.map(\.chatID))
            group.addTask { await self.pins.reconcileAfterReconnect(activeChatIDs: activeChatIDs) }
            for chatID in groupIDs {
                group.addTask { _ = try? await self.groupInfo(chatID: chatID) }
            }
        }
    }

    private func visibleTimelines() -> [ConversationTimelineModel] {
        timelines = timelines.filter { $0.value.value != nil }
        return timelines.values.compactMap(\.value)
    }

    private func scheduleRecovery(chatID: String, membershipOnly: Bool = false) {
        recoveryDirty.insert(chatID)
        if !membershipOnly { fullSnapshotRecoveries.insert(chatID) }
        guard recoveryTasks[chatID] == nil else { return }
        let requestGeneration = generation
        let currentRecovery = recoveryGeneration
        recoveryTasks[chatID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == requestGeneration
                    && self.recoveryGeneration == currentRecovery
                {
                    self.recoveryTasks[chatID] = nil
                }
            }
            repeat {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard self.generation == requestGeneration,
                    self.recoveryGeneration == currentRecovery
                else { return }
                self.recoveryDirty.remove(chatID)
                if self.groupInfoInvalidations.contains(chatID) {
                    _ = try? await self.groupInfo(chatID: chatID)
                    guard self.generation == requestGeneration,
                        self.recoveryGeneration == currentRecovery
                    else { return }
                }
                let fullSnapshot = self.fullSnapshotRecoveries.remove(chatID) != nil
                let models = self.visibleTimelines().filter {
                    $0.chatID == chatID
                        && (fullSnapshot || $0.hasPendingMembershipVisibilityRefresh)
                }
                await withTaskGroup(of: Void.self) { group in
                    for model in models { group.addTask { await model.reconcileAfterReconnect() } }
                }
            } while !Task.isCancelled && self.recoveryDirty.contains(chatID)
        }
    }

    func setConversationStateScope(_ refs: [ConversationRef], for consumer: UUID) {
        guard conversationConsumers[consumer] != refs else { return }
        conversationConsumers[consumer] = refs
        updateConversationStateScope()
    }

    func removeConversationStateScope(for consumer: UUID) {
        guard conversationConsumers.removeValue(forKey: consumer) != nil else { return }
        updateConversationStateScope()
    }

    private func updateConversationStateScope() {
        func ordered(_ refs: [ConversationRef]) -> [ConversationRef] {
            refs.sorted {
                if $0.chatId != $1.chatId { return $0.chatId < $1.chatId }
                return ($0.threadId?.description ?? "") < ($1.threadId?.description ?? "")
            }
        }
        let active = ordered(
            visibleTimelines().map {
                ConversationRef(chatId: $0.chatID, threadId: $0.threadID.flatMap(MessageID.init))
            })
        let lists = ordered(conversationConsumers.values.flatMap { $0 })
        var seen = Set<ConversationKey>()
        let refs = (active + lists).filter {
            seen.insert(ConversationKey(chatID: $0.chatId, threadID: $0.threadId?.description))
                .inserted
        }
        let selected = Array(refs.prefix(512))
        guard selected != conversationStateScope else { return }
        statesRequestID = nil
        statesFullRequestID = nil
        conversationStateScope = selected
        unreadSync.watch(selected)
        conversationStateScopeChanges.send(())
        fallbackConversationStates()
    }

    func beginConversationUnreadWatch(requestID: UInt32) {
        unreadRequestID = requestID
        unreadFullRequestID = nil
    }

    func beginConversationStatesWatch(requestID: UInt32) {
        statesRequestID = requestID
        statesFullRequestID = nil
        readyConversations.removeAll()
        watchedConversations = Set(
            conversationStateScope.map {
                ConversationKey(chatID: $0.chatId, threadID: $0.threadId?.description)
            })
    }

    func clearConversationWatches() {
        unreadRequestID = nil
        unreadFullRequestID = nil
        if unreadSync.mode != .active, state.mainUnread != nil { state.mainUnread = nil }
        statesRequestID = nil
        statesFullRequestID = nil
        watchedConversations.removeAll()
        readyConversations.removeAll()
    }

    private func invalidateConversationWatches() {
        clearConversationWatches()
        conversationWatchInvalidations.send(())
    }

    func conversationStateReady(chatID: String, threadID: String?) -> Bool {
        if unreadSync.mode == .active {
            return unreadSync.isReady(unreadScope(.init(chatID: chatID, threadID: threadID)))
        }
        return state.realtimeStatus == .connected && statesRequestID != nil
            && statesFullRequestID == statesRequestID
            && readyConversations.contains(.init(chatID: chatID, threadID: threadID))
    }

    private func acceptUnread(_ payload: ConversationUnreadPayload) {
        guard unreadSync.mode != .active, state.realtimeStatus == .connected,
            localStateWrites.isEmpty,
            payload.requestId == unreadRequestID,
            payload.full || unreadFullRequestID == payload.requestId
        else { return }
        if payload.full { unreadFullRequestID = payload.requestId }
        // List summaries stay subscribed independently of our session's activity.
        var summaries = payload.full ? [] : state.conversationUnreadSummaries
        for summary in payload.summaries where Self.unreadSummaryKeys.contains(summary.key) {
            if let index = summaries.firstIndex(where: { $0.key == summary.key }) {
                summaries[index] = summary
            } else {
                summaries.append(summary)
            }
        }
        if state.conversationUnreadSummaries != summaries {
            state.conversationUnreadSummaries = summaries
        }
        if payload.full || payload.appBadgeCount != nil {
            let appBadgeCount = payload.appBadgeCount.map { max(0, $0) }
            if state.appBadgeCount != appBadgeCount { state.appBadgeCount = appBadgeCount }
        }
        if payload.full || payload.mainUnread != nil {
            if state.mainUnread != payload.mainUnread { state.mainUnread = payload.mainUnread }
        }
    }

    private func acceptConversationStates(_ payload: ConversationStatesPayload) {
        guard unreadSync.mode != .active, state.realtimeStatus == .connected,
            payload.requestId == statesRequestID,
            payload.full || statesFullRequestID == payload.requestId
        else { return }
        if payload.full {
            statesFullRequestID = payload.requestId
            readyConversations.removeAll()
        }
        for value in payload.states {
            let key = ConversationKey(chatID: value.chatId, threadID: value.threadId?.description)
            guard watchedConversations.contains(key), localStateWrites[key] == nil else { continue }
            readyConversations.insert(key)
            if let fence = readFences[key] {
                if !value.accessible
                    || (payload.full && fence.watchRequestID != payload.requestId)
                {
                    readFences.removeValue(forKey: key)
                } else {
                    guard let cursor = value.lastReadMessageId, cursor >= fence.cursor else {
                        reconcileReadFence(key)
                        continue
                    }
                    readFences.removeValue(forKey: key)
                }
            }
            if var acknowledgement = readAcknowledgements[key] {
                acknowledgement.sawWatchedState = true
                if let cursor = value.lastReadMessageId {
                    acknowledgement.watchedThrough =
                        max(acknowledgement.watchedThrough ?? cursor, cursor)
                    if value.accessible, cursor >= acknowledgement.requestedCursor {
                        clearPendingRead(key, through: cursor)
                    }
                }
                readAcknowledgements[key] = acknowledgement
            }
            rowRevisions[key, default: 0] += 1
            if !value.accessible {
                if historyCache != nil, key.threadID == nil {
                    removeGroupFromLists(chatID: key.chatID)
                    continue
                }
                if deniedReadScopes.insert(key).inserted { invalidatePendingRead(key) }
                confirmedReadCursors.removeValue(forKey: key)
                conversationReadStates.removeValue(forKey: key)
                if key.threadID == nil {
                    if state.chats.contains(where: { $0.id == key.chatID }) {
                        state.chats.removeAll { $0.id == key.chatID }
                    }
                    if state.archivedChats.contains(where: { $0.id == key.chatID }) {
                        state.archivedChats.removeAll { $0.id == key.chatID }
                    }
                } else {
                    if state.threads.contains(where: { $0.conversationKey == key }) {
                        state.threads.removeAll { $0.conversationKey == key }
                    }
                    if state.archivedThreads.contains(where: { $0.conversationKey == key }) {
                        state.archivedThreads.removeAll { $0.conversationKey == key }
                    }
                }
                listStateRevision += 1
            } else {
                deniedReadScopes.remove(key)
            }
            applyReadState(
                .init(
                    lastReadMessageId: value.lastReadMessageId, unreadCount: value.unreadCount,
                    unreadMentions: value.unreadMentions, unreadReactions: value.unreadReactions),
                chatID: key.chatID, threadID: key.threadID, confirmsCursor: value.accessible)
        }
    }

    func conversationReadState(chatID: String, threadID: String?) async throws -> ReadStateResponse
    {
        try await fetchConversationReadState(
            chatID: chatID, threadID: threadID, ignoringWatch: false)
    }

    private func fetchConversationReadState(
        chatID: String, threadID: String?, ignoringWatch: Bool, requireFresh: Bool = false
    ) async throws -> ReadStateResponse {
        guard networkAuthorized else { throw CancellationError() }
        let requestGeneration = generation
        let key = ConversationKey(chatID: chatID, threadID: threadID)
        let usesSync = try await usingUnreadSync()
        guard generation == requestGeneration, networkAuthorized else { throw CancellationError() }
        if usesSync {
            let thread = try activityThreadID(threadID)
            let scope = ConversationRef(chatId: chatID, threadId: thread)
            let attempt = unreadSync.connectionRevision
            _ = try await unreadSync.read(scope, fresh: ignoringWatch || requireFresh)
            guard generation == requestGeneration, unreadSync.connectionRevision == attempt else {
                throw CancellationError()
            }
            unreadSync.flush()
            guard let value = unreadSync.value(scope) else {
                throw APIError.http(status: 404, body: Data())
            }
            cacheReadState(value.readState, key: key)
            return value.readState
        }
        if !ignoringWatch, conversationStateReady(chatID: chatID, threadID: threadID),
            let cached = conversationReadStates[key]
        {
            return cached
        }
        let revision = rowRevisions[key, default: 0]
        rowRevisions[key] = revision
        let readVersion = readStateVersion
        let scopeReadVersion = readStateVersions[key, default: 0]
        let response = try await performGroupRequest(generation: generation) {
            if let threadID {
                return try await apiClient.threadReadState(chatID: chatID, threadID: threadID)
            }
            return try await apiClient.chatReadState(chatID: chatID)
        }
        guard networkAuthorized, unreadSync.mode != .active,
            rowRevisions[key, default: 0] == revision,
            localStateWrites[key] == nil,
            !requireFresh || readStateVersions[key, default: 0] == scopeReadVersion
        else {
            if requireFresh { throw CancellationError() }
            if let cached = conversationReadStates[key] { return cached }
            throw CancellationError()
        }
        let accepted = resolveReadSnapshot(response, key: key, version: readVersion)
        applyReadState(accepted, chatID: chatID, threadID: threadID)
        return accepted
    }

    private func reconcileReadFence(_ key: ConversationKey) {
        guard foregroundActive, readFenceReconciliations.insert(key).inserted else { return }
        // WS invalidations are coalesced, so a later mark-unread/deletion can
        // replace the read acknowledgement. Only a fresh primary read can
        // distinguish that rewind from an older queued state on this scope.
        fallbackConversationStates(key)
    }

    private func fallbackConversationStates(_ key: ConversationKey? = nil) {
        guard foregroundActive, canFetchHistory else { return }
        if unreadSync.mode == .active {
            if let key {
                unreadSync.ensure(unreadScope(key))
            } else {
                unreadSync.watch(conversationStateScope)
            }
            return
        }
        guard unreadSync.mode != .pending,
            !unreadSyncConfirmedForAccount || unreadSync.mode == .legacy
        else { return }
        if let key {
            fallbackKeys.insert(key)
        } else {
            fallbackKeys.formUnion(
                conversationStateScope.map {
                    ConversationKey(chatID: $0.chatId, threadID: $0.threadId?.description)
                })
        }
        guard stateFallbackTask == nil, !fallbackKeys.isEmpty else { return }
        let requestGeneration = generation
        let currentRefresh = refreshGeneration
        let currentFallback = stateFallbackGeneration
        stateFallbackTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == requestGeneration, refreshGeneration == currentRefresh,
                    stateFallbackGeneration == currentFallback
                {
                    stateFallbackTask = nil
                }
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            while !fallbackKeys.isEmpty {
                let keys = fallbackKeys
                fallbackKeys.removeAll()
                for key in keys {
                    guard generation == requestGeneration, refreshGeneration == currentRefresh,
                        !Task.isCancelled
                    else { return }
                    let reconcileRead = readFenceReconciliations.contains(key)
                    let fenceVersion = readFences[key]?.version
                    _ = try? await fetchConversationReadState(
                        chatID: key.chatID, threadID: key.threadID, ignoringWatch: reconcileRead)
                    guard generation == requestGeneration, refreshGeneration == currentRefresh,
                        stateFallbackGeneration == currentFallback
                    else { return }
                    if reconcileRead {
                        readFenceReconciliations.remove(key)
                        if let currentFence = readFences[key], currentFence.version != fenceVersion
                        {
                            reconcileReadFence(key)
                        }
                    }
                }
            }
        }
    }

    private func beginLocalStateWrite(_ key: ConversationKey) {
        localStateWrites[key, default: 0] += 1
        listMutationRevision += 1
        rowRevisions[key, default: 0] += 1
        listStateRevision += 1
        unreadRequestID = nil
        unreadFullRequestID = nil
    }

    private func finishLocalStateWrite(_ key: ConversationKey, generation requestGeneration: Int) {
        guard generation == requestGeneration else { return }
        listMutationRevision += 1
        defer { wakeListSyncAfterMutation() }
        if let count = localStateWrites[key], count > 1 {
            localStateWrites[key] = count - 1
        } else {
            localStateWrites.removeValue(forKey: key)
        }
        rowRevisions[key, default: 0] += 1
        invalidateConversationWatches()
        if localStateWrites[key] == nil, dirtyRows.contains(key) { reconcileRow(key) }
    }

    private func refreshVisibleActivity(
        chatID: String, threadID: String?, mentions: Bool = true, reactions: Bool = true,
        reactionMessageID: MessageID? = nil
    ) {
        for model in visibleTimelines()
        where model.chatID == chatID && model.threadID == threadID {
            model.refreshUnreadActivity(
                mentions: mentions, reactions: reactions, reactionMessageID: reactionMessageID)
        }
    }

    func unreadMentions(chatID: String, threadID: String?) async throws -> UnreadMentionIDsResponse
    {
        guard foregroundActive else { throw CancellationError() }
        let root = try activityThreadID(threadID)
        return try await performGroupRequest(generation: generation) {
            try await apiClient.unreadMentions(chatID: chatID, threadID: root)
        }
    }

    func unreadReactions(chatID: String, threadID: String?, after: String?) async throws
        -> UnreadReactionIDsResponse
    {
        guard foregroundActive else { throw CancellationError() }
        let root = try activityThreadID(threadID)
        return try await performGroupRequest(generation: generation) {
            try await apiClient.unreadReactions(chatID: chatID, threadID: root, after: after)
        }
    }

    func acknowledgeReactions(chatID: String, threadID: String?, readThrough: String?) async throws
        -> UnreadReactionsAckResponse
    {
        guard foregroundActive else { throw CancellationError() }
        let root = try activityThreadID(threadID)
        let requestGeneration = generation
        let key = ConversationKey(chatID: chatID, threadID: threadID)
        beginLocalStateWrite(key)
        defer { finishLocalStateWrite(key, generation: requestGeneration) }
        let response = try await performGroupRequest(generation: generation) {
            try await apiClient.acknowledgeReactions(
                chatID: chatID, threadID: root, readThrough: readThrough)
        }
        guard foregroundActive else { throw CancellationError() }
        // The write's response has no revision. On an opted-in socket don't
        // overwrite a newer reaction push (or message advance) with its count.
        if unreadSync.mode == .active || unreadSyncConfirmedForAccount && unreadSync.mode != .legacy
        {
            unreadSync.invalidate(unreadScope(key))
            return response
        }
        // Reaction acknowledgement never advances the ordinary message read cursor.
        if let threadID, let thread = thread(chatID: chatID, threadID: threadID) {
            applyReadState(
                .init(
                    lastReadMessageId: thread.lastReadMessageId, unreadCount: thread.unreadCount,
                    unreadMentions: thread.unreadMentions, unreadReactions: response.unreadReactions
                ),
                chatID: chatID, threadID: threadID, confirmsCursor: false)
        } else if threadID == nil, let chat = chat(id: chatID) {
            applyReadState(
                .init(
                    lastReadMessageId: chat.lastReadMessageId, unreadCount: chat.unreadCount,
                    unreadMentions: chat.unreadMentions, unreadReactions: response.unreadReactions),
                chatID: chatID, threadID: nil, confirmsCursor: false)
        } else if let cached = conversationReadStates[key] {
            applyReadState(
                .init(
                    lastReadMessageId: cached.lastReadMessageId, unreadCount: cached.unreadCount,
                    unreadMentions: cached.unreadMentions, unreadReactions: response.unreadReactions
                ),
                chatID: chatID, threadID: threadID, confirmsCursor: false)
        }
        return response
    }

    private func activityThreadID(_ threadID: String?) throws -> MessageID? {
        guard let threadID else { return nil }
        guard let root = MessageID(threadID) else { throw APIError.unexpectedResponse }
        return root
    }

    func reactionDetails(chatID: String, messageID: MessageID) async throws
        -> ReactionDetailResponse
    {
        try Task.checkCancellation()
        let requestGeneration = generation
        do {
            let response = try await apiClient.getReactionDetails(
                chatID: chatID, messageID: messageID)
            try Task.checkCancellation()
            guard generation == requestGeneration else { throw CancellationError() }
            return response
        } catch {
            guard generation == requestGeneration else { throw CancellationError() }
            if case APIError.invalidToken = error { await onInvalidToken() }
            throw error
        }
    }

    /// Feature entry points may open an authorized chat before its list refresh arrives.
    /// Keep the selection resolvable through the same list reducer used by live updates.
    func retainChatForNavigation(_ chat: ChatListItem) {
        guard self.chat(id: chat.id) == nil else { return }
        listStateRevision += 1
        rowRevisions[.init(chatID: chat.id), default: 0] += 1
        install(chat)
    }

    func createGroup(name: String) async throws -> ChatListItem {
        let response = try await performGroupRequest(generation: generation) {
            try await apiClient.createGroup(name: name)
        }
        let chat = ChatListItem(
            id: response.id, name: response.name, unreadCount: 0, archived: false, kind: .group)
        retainChatForNavigation(chat)
        invalidateChatList()
        return chat
    }

    private func resetInviteCards() {
        for task in inviteCardTasks.values { task.cancel() }
        inviteCardTasks.removeAll()
    }

    /// Share only simultaneous card reads; reopening must recheck revocation.
    func groupInviteCard(code: String) async throws -> GroupInviteCard {
        if let task = inviteCardTasks[code] { return try await task.value }
        let task = Task { [generation] in
            try await performGroupRequest(generation: generation) {
                try await apiClient.groupInviteCard(code: code)
            }
        }
        inviteCardTasks[code] = task
        defer {
            if inviteCardTasks[code] == task { inviteCardTasks.removeValue(forKey: code) }
        }
        return try await task.value
    }

    func inviteMedals(chatID: String) async throws -> [InviteMedal] {
        try await performGroupRequest(generation: generation, managedChatID: chatID) {
            try await apiClient.inviteMedals(chatID: chatID)
        }
    }

    func inviteReadAccessGroups(chatID: String) async throws -> [InviteReadAccessGroup] {
        try await performGroupRequest(generation: generation, managedChatID: chatID) {
            try await apiClient.inviteReadAccessGroups(chatID: chatID)
        }
    }

    func applyForGroupInvite(code: String, verificationMessage: String?) async throws
        -> InviteJoinRequest
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.applyForGroupInvite(
                code: code, verificationMessage: verificationMessage)
        }
    }

    func listInviteJoinRequests(chatID: String, after: String?) async throws
        -> InviteJoinRequestsPage
    {
        try await performGroupRequest(generation: generation, managedChatID: chatID) {
            try await apiClient.listInviteJoinRequests(chatID: chatID, after: after)
        }
    }

    func decideInviteJoinRequest(id: String, decision: InviteJoinRequestDecision) async throws
        -> InviteJoinRequest
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.decideInviteJoinRequest(id: id, decision: decision)
        }
    }

    func previewGroupInvite(code: String) async throws -> GroupInvitePreview {
        try await performGroupRequest(generation: generation) {
            try await apiClient.previewGroupInvite(code: code)
        }
    }

    func redeemGroupInvite(code: String) async throws -> ChatListItem {
        let response = try await performGroupRequest(generation: generation) {
            try await apiClient.redeemGroupInvite(code: code)
        }
        acceptGroupInfo(response)
        let chat = groupChatSnapshot(response)
        retainChatForNavigation(chat)
        invalidateChatList()
        return chat
    }

    private func knownChatKind(chatID: String) -> ChatKind? {
        groupInfoByChatID[chatID]?.kind ?? chat(id: chatID)?.kind
            ?? state.threads.first { $0.chatId == chatID }?.chatKind
            ?? state.archivedThreads.first { $0.chatId == chatID }?.chatKind
    }

    func groupChatWriteRestricted(chatID: String) -> Bool {
        currentUserProfile?.groupChatWriteRestricted == true
            && knownChatKind(chatID: chatID) == .group
    }

    private func requireGroupChatWritePermission(chatID: String) throws {
        if groupChatWriteRestricted(chatID: chatID) {
            throw SpeakingWriteError.groupChatWriteRestricted
        }
    }

    func acceptGroupChatWriteRejection(_ error: Error) {
        guard (error as? APIError)?.isGroupChatWriteRestricted == true,
            let profile = currentUserProfile
        else { return }
        // Every refusal fences an older profile read, even when already restricted.
        groupChatWriteRevision &+= 1
        currentUserProfile = profile.withGroupChatWriteRestriction(true)
    }

    func refreshGroupChatWriteRestriction() async {
        guard let profile = currentUserProfile else { return }
        let current = generation
        groupChatWriteRevision &+= 1
        let revision = groupChatWriteRevision
        do {
            let refreshed = try await apiClient.me()
            guard current == generation, revision == groupChatWriteRevision,
                refreshed.uid == profile.uid, currentUserProfile?.uid == profile.uid,
                let restricted = refreshed.groupChatWriteRestricted
            else { return }
            currentUserProfile = currentUserProfile?.withGroupChatWriteRestriction(restricted)
        } catch {
            guard current == generation else { return }
            if case APIError.invalidToken = error { await onInvalidToken() }
        }
    }

    func speakingMode(chatID: String) -> SpeakingMode? {
        groupInfoByChatID[chatID]?.effectiveSpeakingMode
    }

    func canMentionEveryone(chatID: String, threadID: String?) -> Bool {
        guard threadID == nil, !groupInfoInvalidations.contains(chatID),
            let info = groupInfoByChatID[chatID]
        else { return false }
        return info.kind == .group && info.myRole == .admin
    }

    /// Membership and kind remain server decisions. A quote is still a main send;
    /// only an actual destination thread changes the speaking action.
    func requireSpeakingPermission(chatID: String, threadID: String?, freshThread: Bool = false)
        async throws
    {
        let requestGeneration = generation
        // A loaded DM row already authorizes its kind; speaking policy never
        // changes direct-message authorization or requires a group-info preflight.
        if !freshThread, chat(id: chatID)?.kind == .dm { return }
        let info: GroupInfoResponse
        if let cached = groupInfoByChatID[chatID], !groupInfoInvalidations.contains(chatID) {
            info = cached
        } else {
            info = try await groupInfo(chatID: chatID)
        }
        guard generation == requestGeneration else { throw CancellationError() }
        guard !groupInfoInvalidations.contains(chatID) else {
            throw SpeakingWriteError.unavailable
        }
        guard info.kind == .group else { return }
        try requireGroupChatWritePermission(chatID: chatID)
        if info.myRole == .admin { return }
        guard info.myRole != nil, let mode = info.effectiveSpeakingMode else {
            throw SpeakingWriteError.unavailable
        }
        if let threadID {
            guard let rootID = MessageID(threadID) else { throw SpeakingWriteError.unavailable }
            if mode == .readOnly { throw SpeakingWriteError.restricted(mode) }
            if mode == .repliesOnly {
                let exists: Bool
                if !freshThread, let cached = cachedThreadExistence(chatID: chatID, rootID: rootID)
                {
                    exists = cached
                } else {
                    let root = try await forwardSourceMessage(chatID: chatID, messageID: rootID)
                    guard generation == requestGeneration else { throw CancellationError() }
                    guard root.chatId == chatID, root.id == rootID, root.replyRootId == nil,
                        !root.isDeleted || root.threadInfo != nil
                    else {
                        throw SpeakingWriteError.unavailable
                    }
                    exists = root.threadInfo != nil
                    if exists {
                        confirmedThreadRoots.insert(.init(chatID: chatID, threadID: threadID))
                    }
                }
                if groupInfoInvalidations.contains(chatID)
                    || groupInfoByChatID[chatID]?.effectiveSpeakingMode != mode
                {
                    try await requireSpeakingPermission(
                        chatID: chatID, threadID: threadID, freshThread: freshThread)
                    return
                }
                guard groupInfoByChatID[chatID]?.myRole != nil else {
                    throw SpeakingWriteError.unavailable
                }
                guard exists else { throw SpeakingWriteError.restricted(mode) }
            }
        } else if !mode.allowsMainMessages {
            throw SpeakingWriteError.restricted(mode)
        }
        try requireGroupChatWritePermission(chatID: chatID)
        guard generation == requestGeneration else { throw CancellationError() }
    }

    /// Only an actual root's threadInfo proves existence. Reply counts and
    /// preview records are not substitutes, including when the count is zero.
    private func cachedThreadExistence(chatID: String, rootID: MessageID) -> Bool? {
        let key = ConversationKey(chatID: chatID, threadID: rootID.description)
        if confirmedThreadRoots.contains(key) { return true }
        var sawRoot = false
        for timeline in timelines.values {
            guard let model = timeline.value, model.chatID == chatID else { continue }
            for row in model.rows {
                guard case .message(let row) = row, let message = row.entry.remoteMessage,
                    message.chatId == chatID, message.id == rootID, message.replyRootId == nil
                else { continue }
                if message.threadInfo != nil {
                    confirmedThreadRoots.insert(key)
                    return true
                }
                sawRoot = true
            }
        }
        return sawRoot ? false : nil
    }

    func effectiveSpeakingMode(
        group: SpeakingMode?, personal: SpeakingMode?, role: GroupRole?
    ) -> SpeakingMode? {
        guard let role else { return nil }
        if role == .admin { return .unrestricted }
        guard let group, let personal else { return nil }
        func rank(_ mode: SpeakingMode) -> Int {
            switch mode {
            case .unrestricted: 0
            case .threadsOnly: 1
            case .repliesOnly: 2
            case .readOnly: 3
            }
        }
        return rank(group) >= rank(personal) ? group : personal
    }

    func currentSavedSendDecision(for key: ConversationKey) -> Bool? {
        if groupChatWriteRestricted(chatID: key.chatID) { return false }
        return historyCache?.accessRevoked(key.chatID) == true ? false : savedSendDecisions[key]
    }

    func savedSendDecision(for key: ConversationKey) async -> Bool? {
        if let decision = currentSavedSendDecision(for: key) { return decision }
        guard let historyCache, historyCache.isAvailable, sendPermissionVersions[key.chatID] == nil
        else { return nil }
        let current = generation
        let peerVersion = peerPermissionVersion
        do {
            let context = try await historyCache.read { try await $0.cachedScopeContext(key) }
            guard current == generation, peerVersion == peerPermissionVersion,
                sendPermissionVersions[key.chatID] == nil, !Task.isCancelled
            else { return nil }
            if let decision = currentSavedSendDecision(for: key) { return decision }
            guard let decision = context?.canSend else { return nil }
            sendPermissionPeers[key.chatID] = context?.sendPeerUID
            savedSendDecisions[key] = decision
            return decision
        } catch { return nil }
    }

    func rememberSendDecision(_ allowed: Bool, for key: ConversationKey) {
        guard canFetchHistory, historyCache?.accessRevoked(key.chatID) != true else { return }
        guard !groupChatWriteRestricted(chatID: key.chatID) else { return }
        if !allowed { dispatchPermissionChecks.remove(key) }
        let peer = groupInfoByChatID[key.chatID]?.peer?.uid ?? chat(id: key.chatID)?.peer?.uid
        guard savedSendDecisions[key] != allowed || sendPermissionPeers[key.chatID] != peer else {
            return
        }
        sendPermissionPeers[key.chatID] = peer
        savedSendDecisions[key] = allowed
        historyCache?.submit(required: !allowed) { store, epoch in
            try await store.cacheSendDecision(allowed, in: key, peerUID: peer, epoch: epoch)
        }
    }

    func hasCurrentGroupWriteInfo(chatID: String) -> Bool {
        groupInfoByChatID[chatID] != nil && !groupInfoInvalidations.contains(chatID)
            && historyCache?.accessRevoked(chatID) != true
    }

    func savedCompleteThread(chatID: String, rootID: MessageID, limit: Int) async throws
        -> [MessageResponse]
    {
        guard let historyCache, !historyCache.accessRevoked(chatID) else {
            throw ForwardDestinationPicker.SourceError.unavailable
        }
        let key = ConversationKey(chatID: chatID, threadID: rootID.description)
        guard
            let messages = try await historyCache.read({
                try await $0.completeCachedThread(key, limit: limit)
            }),
            !historyCache.accessRevoked(chatID)
        else { throw ForwardDestinationPicker.SourceError.unavailable }
        guard messages.count <= limit else { throw ForwardDestinationPicker.SourceError.tooMany }
        return messages
    }

    /// A picker read must not select, mark read, or install the destination timeline.
    func forwardRecentMessages(destination: ConversationListItem) async throws -> [MessageResponse]
    {
        let requestGeneration = generation
        let network = readNetworkVersion
        guard canFetchHistory, historyCache?.accessRevoked(destination.id.chatID) != true else {
            throw APIError.unavailable
        }
        let page = try await performGroupRequest(generation: requestGeneration) {
            try await apiClient.listMessages(
                chatID: destination.id.chatID,
                query: .init(max: 20, threadID: destination.id.threadID))
        }
        guard network == readNetworkVersion, canFetchHistory,
            historyCache?.accessRevoked(destination.id.chatID) != true
        else { throw CancellationError() }
        return page.messages.sorted { $0.id < $1.id }
    }

    /// Accept only a matching server receipt; forwarding never enters the outbox.
    func sendForward(_ params: SendForwardParams) async throws -> SendForwardResponse {
        let requestGeneration = generation
        guard canFetchHistory, let uid = currentUserProfile?.uid else {
            throw APIError.unavailable
        }
        let response = try await performGroupRequest(generation: requestGeneration) {
            try await apiClient.sendForward(params)
        }
        if let message = response.message {
            guard message.id == response.messageId,
                message.clientGeneratedId == params.clientGeneratedId,
                message.sender.uid == uid, message.chatId == params.chatId,
                message.replyRootId == params.threadId
            else { throw APIError.unexpectedResponse }
            historyCache?.accept(.message(message), fromSocket: false)
            applyMessageCreation(message, currentUserID: uid)
        }
        return response
    }

    func prepareForwardDestination(_ key: ConversationKey) async throws {
        try requireGroupChatWritePermission(chatID: key.chatID)
        guard historyCache != nil else {
            try await requireSpeakingPermission(chatID: key.chatID, threadID: key.threadID)
            return
        }
        if await savedSendDecision(for: key) == true { return }
        guard canFetchHistory else { throw SpeakingWriteError.unavailable }
        try await checkDestinationWrite(key)
    }

    private func authorizeEnqueue(_ key: ConversationKey) async throws {
        let current = generation
        try await prepareForwardDestination(key)
        guard current == generation, currentSavedSendDecision(for: key) == true, !Task.isCancelled
        else { throw SpeakingWriteError.unavailable }
    }

    struct SendPermissionStamp: Equatable {
        fileprivate let session: Int
        let network: Int
        fileprivate let permission: Int
        fileprivate let peer: Int
    }

    func sendPermissionStamp(for key: ConversationKey) -> SendPermissionStamp {
        .init(
            session: generation, network: readNetworkVersion,
            permission: sendPermissionVersions[key.chatID, default: 0], peer: peerPermissionVersion)
    }

    func rememberVerifiedSendPermission(for key: ConversationKey, stamp: SendPermissionStamp) {
        guard canFetchHistory, !Task.isCancelled, stamp == sendPermissionStamp(for: key),
            hasCurrentGroupWriteInfo(chatID: key.chatID)
        else { return }
        dispatchPermissionChecks.insert(key)
        rememberSendDecision(true, for: key)
    }

    private func authorizeDispatch(_ key: ConversationKey) async throws {
        guard canFetchHistory else { throw CancellationError() }
        try requireGroupChatWritePermission(chatID: key.chatID)
        guard historyCache?.accessRevoked(key.chatID) != true else {
            throw SpeakingWriteError.unavailable
        }
        if !dispatchPermissionChecks.contains(key) {
            try await checkDestinationWrite(key)
            guard dispatchPermissionChecks.contains(key) else { throw CancellationError() }
        }
    }

    private func checkDestinationWrite(_ key: ConversationKey) async throws {
        let current = generation
        let network = readNetworkVersion
        guard canFetchHistory, historyCache?.accessRevoked(key.chatID) != true else {
            throw SpeakingWriteError.unavailable
        }
        do {
            let info = try await groupInfo(chatID: key.chatID)
            let stamp = sendPermissionStamp(for: key)
            if info.kind == .dm {
                guard info.myRole != nil, let peer = info.peer else {
                    throw SpeakingWriteError.unavailable
                }
                let relationship = try await friendRelationship(peerUID: peer.uid)
                guard stamp == sendPermissionStamp(for: key) else { throw CancellationError() }
                guard relationship.canDm, relationship.blocking != true,
                    relationship.blockedBy != true,
                    relationship.dmChatId == nil || relationship.dmChatId == key.chatID
                else { throw SpeakingWriteError.unavailable }
            } else {
                try await requireSpeakingPermission(
                    chatID: key.chatID, threadID: key.threadID, freshThread: true)
            }
            guard current == generation, network == readNetworkVersion,
                stamp == sendPermissionStamp(for: key), canFetchHistory, !Task.isCancelled,
                hasCurrentGroupWriteInfo(chatID: key.chatID)
            else { throw CancellationError() }
            rememberVerifiedSendPermission(for: key, stamp: stamp)
        } catch {
            guard current == generation else { throw CancellationError() }
            if error is SpeakingWriteError { rememberSendDecision(false, for: key) }
            throw error
        }
    }

    private func invalidateSendPermissions(chatID: String) {
        sendPermissionVersions[chatID, default: 0] &+= 1
        if savedSendDecisions.keys.contains(where: { $0.chatID == chatID }) {
            savedSendDecisions = savedSendDecisions.filter { $0.key.chatID != chatID }
        }
        dispatchPermissionChecks = dispatchPermissionChecks.filter { $0.chatID != chatID }
        historyCache?.submit(required: true) {
            try await $0.invalidateSendDecisions(chatID: chatID, epoch: $1)
        }
    }

    private func invalidateSendPermissions(peerUID: Int32) {
        peerPermissionVersion &+= 1
        for (chatID, peer) in sendPermissionPeers where peer == peerUID {
            invalidateSendPermissions(chatID: chatID)
        }
        historyCache?.submit(required: true) {
            try await $0.invalidateSendDecisions(peerUID: peerUID, epoch: $1)
        }
    }

    private func acceptGroupSpeakingMode(_ response: GroupSpeakingModeResponse) {
        invalidateSendPermissions(chatID: response.chatId)
        groupInfoRevisions[response.chatId, default: 0] += 1
        groupSpeakingRevisions[response.chatId, default: 0] += 1
        if let info = groupInfoByChatID[response.chatId] {
            groupInfoByChatID[response.chatId] = info.withSpeakingState(
                speakingMode: response.speakingMode, mySpeakingMode: info.mySpeakingMode,
                effectiveSpeakingMode: effectiveSpeakingMode(
                    group: response.speakingMode, personal: info.mySpeakingMode, role: info.myRole),
                myRole: info.myRole)
        } else {
            groupInfoInvalidations.insert(response.chatId)
            scheduleRecovery(chatID: response.chatId, membershipOnly: true)
        }
    }

    private func acceptMemberSpeakingMode(_ response: MemberSpeakingModeResponse) {
        memberSpeakingRevisions[response.chatId, default: [:]][response.uid, default: 0] += 1
        memberSpeakingModesByChatID[response.chatId, default: [:]][response.uid] = response
        groupMemberChanges.send(
            .init(
                chatID: response.chatId, uid: response.uid,
                member: .init(
                    uid: response.uid, role: response.role, speakingMode: response.speakingMode)))
        guard response.uid == currentUserProfile?.uid else { return }
        groupRoleRevisions[response.chatId, default: 0] &+= 1
        joinRequestInbox.acceptRole(response.role, chatID: response.chatId, fromEvent: true)
        invalidateSendPermissions(chatID: response.chatId)
        groupInfoRevisions[response.chatId, default: 0] += 1
        if let info = groupInfoByChatID[response.chatId] {
            if info.speakingMode != response.groupSpeakingMode {
                groupSpeakingRevisions[response.chatId, default: 0] += 1
            }
            groupInfoByChatID[response.chatId] = info.withSpeakingState(
                speakingMode: response.groupSpeakingMode, mySpeakingMode: response.speakingMode,
                effectiveSpeakingMode: response.effectiveSpeakingMode, myRole: response.role)
            if info.myRole != response.role {
                membershipPolicyRevisions[response.chatId, default: 0] += 1
                conversationMessages.invalidateMembershipSnapshots(chatID: response.chatId)
                groupInfoInvalidations.insert(response.chatId)
                invalidateMembershipVisibility(chatID: response.chatId)
            }
        } else {
            groupInfoInvalidations.insert(response.chatId)
            scheduleRecovery(chatID: response.chatId, membershipOnly: true)
        }
    }

    private func memberSpeakingSnapshot(_ member: MemberResponse, chatID: String)
        -> MemberSpeakingModeResponse?
    {
        guard let groupMode = groupInfoByChatID[chatID]?.speakingMode,
            let personal = member.speakingMode,
            let effective = effectiveSpeakingMode(
                group: groupMode, personal: personal, role: member.role)
        else { return nil }
        return .init(
            chatId: chatID, uid: member.uid, role: member.role, speakingMode: personal,
            groupSpeakingMode: groupMode, effectiveSpeakingMode: effective)
    }

    private func acceptGroupInfo(_ info: GroupInfoResponse) {
        groupRoleRevisions[info.id, default: 0] &+= 1
        if info.kind == .group, let role = info.myRole {
            joinRequestInbox.acceptRole(role, chatID: info.id)
        }
        if info.myRole != nil { historyCache?.confirmAccess(info.id) }
        if let previous = groupInfoByChatID[info.id],
            previous.myRole != info.myRole
                || previous.effectiveSpeakingMode != info.effectiveSpeakingMode
        {
            invalidateSendPermissions(chatID: info.id)
        } else if info.kind == .group, info.myRole == nil {
            invalidateSendPermissions(chatID: info.id)
        }
        groupInfoRevisions[info.id, default: 0] += 1
        if groupInfoByChatID[info.id]?.speakingMode != info.speakingMode {
            groupSpeakingRevisions[info.id, default: 0] += 1
        }
        groupInfoByChatID[info.id] = info
        groupInfoInvalidations.remove(info.id)
        if let uid = currentUserProfile?.uid {
            if let role = info.myRole, let personal = info.mySpeakingMode,
                let group = info.speakingMode, let effective = info.effectiveSpeakingMode
            {
                let member = MemberSpeakingModeResponse(
                    chatId: info.id, uid: uid, role: role, speakingMode: personal,
                    groupSpeakingMode: group, effectiveSpeakingMode: effective)
                if memberSpeakingModesByChatID[info.id]?[uid] != member {
                    memberSpeakingRevisions[info.id, default: [:]][uid, default: 0] += 1
                    memberSpeakingModesByChatID[info.id, default: [:]][uid] = member
                }
            } else if info.myRole == nil {
                memberSpeakingRevisions[info.id, default: [:]][uid, default: 0] += 1
                memberSpeakingModesByChatID[info.id]?.removeValue(forKey: uid)
            }
        }
        if let policy = info.membershipMessagePolicy {
            acceptMembershipPolicy(policy, chatID: info.id)
        }
    }

    private func acceptChatSettings(_ settings: ChatSettings, coveredByList: Bool = false) {
        guard membershipChatSettings != settings else { return }
        if networkAuthorized && !coveredByList {
            historyCache?.invalidatePolicy(settings: settings)
        }
        let membershipChanged =
            membershipChatSettings?.showMembershipMessages != settings.showMembershipMessages
        membershipChatSettings = settings
        unreadSync.applySettings(settings)
        membershipSettingsRevision += 1
        if currentUserProfile?.showMembershipMessages != settings.showMembershipMessages
            || currentUserProfile?.showUnreadMessageCount != settings.showUnreadMessageCount
        {
            currentUserProfile = currentUserProfile?.withChatSettings(settings)
        }
        conversationMessages.setMembershipSettings(settings)
        if membershipChanged { invalidateMembershipVisibility(coveredByList: coveredByList) }
    }

    private func acceptMembershipPolicy(
        _ policy: MembershipMessagePolicy, chatID: String, coveredByList: Bool = false
    ) {
        guard membershipPolicies[chatID] != policy else { return }
        if !coveredByList { historyCache?.invalidatePolicy(chatID: chatID, policy: policy) }
        membershipPolicies[chatID] = policy
        membershipPolicyRevisions[chatID, default: 0] += 1
        if let info = groupInfoByChatID[chatID] {
            groupInfoByChatID[chatID] = info.withMembershipMessagePolicy(policy)
        }
        conversationMessages.setMembershipPolicy(policy, chatID: chatID)
        invalidateMembershipVisibility(chatID: chatID, coveredByList: coveredByList)
    }

    private func displayFilteredSnapshot(_ chat: ChatListItem) -> ChatListItem {
        var chat = membershipPolicies[chat.id].map { chat.withMembershipMessagePolicy($0) } ?? chat
        if let preview = chat.lastMessage {
            let redacted = redactingDeletedPreview(preview, chatID: chat.id)
            if redacted != preview { chat = chat.withPreview(redacted) }
        }
        guard chat.kind == .group, chat.lastMessage?.systemKind?.isMembership == true,
            conversationMessages.hidesMembershipMessages(chatID: chat.id)
                || chat.membershipMessagePolicy?.canView == false
        else { return chat }
        return chat.withPreview(nil, preserveActivity: true)
    }

    private func displayFilteredSnapshot(_ thread: ThreadListItem) -> ThreadListItem {
        let hidesMembership =
            thread.chatKind == .group
            && conversationMessages.hidesMembershipMessages(chatID: thread.chatId)
        let root =
            hidesMembership && thread.threadRootMessage.systemKind?.isMembership == true
            ? thread.threadRootMessage.redactedForDeletion()
            : redactingDeletedPreview(thread.threadRootMessage, chatID: thread.chatId)
        let reply =
            hidesMembership && thread.lastReply?.systemKind?.isMembership == true
            ? nil : thread.lastReply.map { redactingDeletedPreview($0, chatID: thread.chatId) }
        guard root != thread.threadRootMessage || reply != thread.lastReply else { return thread }
        return thread.withActivity(root: root, lastReply: reply)
    }

    private func invalidateMembershipVisibility(chatID: String? = nil, coveredByList: Bool = false)
    {
        listStateRevision += 1
        if !coveredByList {
            dirtyLists.formUnion([.chats, .archivedChats].filter { refreshTasks[$0] != nil })
        }
        var chatIDs = Set(
            (state.chats + state.archivedChats).filter {
                $0.kind == .group && (chatID == nil || $0.id == chatID)
            }.map(\.id))
        chatIDs.formUnion(
            visibleTimelines().filter {
                $0.isGroupChat && $0.threadID == nil && (chatID == nil || $0.chatID == chatID)
            }.map(\.chatID))
        if let chatID { chatIDs.insert(chatID) }
        state.chats = state.chats.map(displayFilteredSnapshot)
        state.archivedChats = state.archivedChats.map(displayFilteredSnapshot)
        state.threads = state.threads.map(displayFilteredSnapshot)
        state.archivedThreads = state.archivedThreads.map(displayFilteredSnapshot)
        invalidateConversationWatches()
        for id in chatIDs {
            let key = ConversationKey(chatID: id)
            if !coveredByList {
                reconcileRow(key)
                fallbackConversationStates(key)
            }
            scheduleRecovery(chatID: id, membershipOnly: true)
        }
    }

    func updateChatSettings(
        showMembershipMessages: Bool? = nil, showUnreadMessageCount: Bool? = nil
    ) async throws -> ChatSettings {
        let requestGeneration = generation
        membershipSettingsWrites += 1
        membershipSettingsRevision += 1
        if showMembershipMessages != nil {
            conversationMessages.invalidateMembershipSnapshots()
            invalidateMembershipVisibility()
        }
        defer {
            if generation == requestGeneration {
                membershipSettingsWrites -= 1
                membershipSettingsRevision += 1
                wakeListSyncAfterMutation()
                if showMembershipMessages != nil {
                    conversationMessages.invalidateMembershipSnapshots()
                    invalidateMembershipVisibility()
                }
            }
        }
        return try await serializeGroupMutation(chatID: "\0membership-settings") {
            let response = try await self.performGroupRequest(generation: requestGeneration) {
                try await self.apiClient.updateChatSettings(
                    .init(
                        showMembershipMessages: showMembershipMessages,
                        showUnreadMessageCount: showUnreadMessageCount))
            }
            self.acceptChatSettings(response)
            return response
        }
    }

    func updateGroupSpeakingMode(chatID: String, speakingMode: SpeakingMode) async throws
        -> GroupSpeakingModeResponse
    {
        let requestGeneration = generation
        return try await serializeGroupMutation(chatID: chatID) {
            guard self.generation == requestGeneration else { throw CancellationError() }
            self.groupInfoRevisions[chatID, default: 0] += 1
            self.groupSpeakingRevisions[chatID, default: 0] += 1
            let revision = self.groupSpeakingRevisions[chatID, default: 0]
            let response = try await self.performGroupRequest(
                generation: requestGeneration, managedChatID: chatID
            ) {
                try await self.apiClient.updateGroupSpeakingMode(
                    chatID: chatID, speakingMode: speakingMode)
            }
            guard response.chatId == chatID else { throw APIError.unexpectedResponse }
            if self.groupSpeakingRevisions[chatID, default: 0] == revision {
                self.acceptGroupSpeakingMode(response)
            }
            return .init(
                chatId: chatID,
                speakingMode: self.groupInfoByChatID[chatID]?.speakingMode ?? response.speakingMode)
        }
    }

    func updateMemberSpeakingMode(chatID: String, uid: Int32, speakingMode: SpeakingMode)
        async throws -> MemberSpeakingModeResponse
    {
        let requestGeneration = generation
        return try await serializeGroupMutation(chatID: chatID) {
            guard self.generation == requestGeneration else { throw CancellationError() }
            try self.requireMemberManagement(chatID: chatID, uid: uid)
            let revision = self.memberSpeakingRevisions[chatID]?[uid] ?? 0
            guard self.memberSpeakingModesByChatID[chatID]?[uid]?.role != .admin else {
                throw GroupMembersActionError.notAuthorized
            }
            let response = try await self.performGroupRequest(
                generation: requestGeneration, managedChatID: chatID
            ) {
                try await self.apiClient.updateMemberSpeakingMode(
                    chatID: chatID, uid: uid, speakingMode: speakingMode)
            }
            guard response.chatId == chatID, response.uid == uid else {
                throw APIError.unexpectedResponse
            }
            if (self.memberSpeakingRevisions[chatID]?[uid] ?? 0) == revision {
                let member = MemberResponse(
                    uid: uid, role: response.role, speakingMode: response.speakingMode)
                self.acceptMemberSpeakingMode(
                    self.memberSpeakingSnapshot(member, chatID: chatID) ?? response)
            }
            return self.memberSpeakingModesByChatID[chatID]?[uid] ?? response
        }
    }

    func groupChatSnapshot(_ info: GroupInfoResponse) -> ChatListItem {
        chat(id: info.id)
            ?? ChatListItem(
                id: info.id, name: info.name, avatar: info.avatar, unreadCount: 0,
                archived: false, kind: info.kind, peer: info.peer,
                membershipMessagePolicy: info.membershipMessagePolicy)
    }

    func listGroupInvites(chatID: String, after: String? = nil) async throws -> GroupInvitesPage {
        try await performGroupRequest(generation: generation, managedChatID: chatID) {
            try await apiClient.listGroupInvites(chatID: chatID, activeOnly: true, after: after)
        }
    }

    func createGroupInvite(body: CreateGroupInviteBody) async throws -> GroupInvite {
        let requestGeneration = generation
        let source = try await groupInfo(chatID: body.chatId)
        guard source.kind == .group, source.myRole == .admin else {
            throw SpeakingWriteError.unavailable
        }
        do {
            return try await performGroupRequest(generation: requestGeneration) {
                try await apiClient.createGroupInvite(body: body)
            }
        } catch let error as APIError {
            // Loss of prerequisite membership and loss of admin access both return 403.
            switch error {
            case .http(403, _), .invalidResponse(403):
                _ = try? await groupInfo(chatID: body.chatId)
            default: break
            }
            throw error
        }
    }

    func revokeGroupInvite(id: String, chatID: String) async throws {
        try await performGroupRequest(generation: generation, managedChatID: chatID) {
            try await apiClient.revokeGroupInvite(id: id)
        }
    }

    /// Resolve the server-authoritative DM, never create one as a side effect of sending an invite.
    func groupInviteDestination(peerUID: Int32) async throws -> ChatListItem {
        let requestGeneration = generation
        let relationship = try await friendRelationship(peerUID: peerUID)
        guard let chatID = relationship.dmChatId else {
            throw GroupInviteDeliveryError.noDirectChat
        }
        try GroupInviteDeliveryError.requireDirectPermission(relationship)
        let destination = try await checkedGroupInviteDestination(
            chatID: chatID, relationship: relationship)
        guard generation == requestGeneration, !Task.isCancelled else { throw CancellationError() }
        guard destination.kind == .dm, destination.peer?.uid == peerUID else {
            throw SpeakingWriteError.unavailable
        }
        return destination
    }

    /// Recheck membership, relationship and main-message speaking permission before confirmation and dispatch.
    func groupInviteDestination(chatID: String) async throws -> ChatListItem {
        try await checkedGroupInviteDestination(chatID: chatID, relationship: nil)
    }

    private func checkedGroupInviteDestination(
        chatID: String, relationship knownRelationship: FriendRelationshipResponse?
    ) async throws -> ChatListItem {
        let requestGeneration = generation
        let info = try await groupInfo(chatID: chatID)
        guard info.id == chatID, info.myRole != nil,
            historyCache?.accessRevoked(chatID) != true
        else { throw SpeakingWriteError.unavailable }
        if info.kind == .dm {
            guard let peer = info.peer else { throw SpeakingWriteError.unavailable }
            let relationship: FriendRelationshipResponse
            if let knownRelationship {
                guard knownRelationship.peerUid == peer.uid else {
                    throw SpeakingWriteError.unavailable
                }
                relationship = knownRelationship
            } else {
                relationship = try await friendRelationship(peerUID: peer.uid)
            }
            guard let directChatID = relationship.dmChatId else {
                throw GroupInviteDeliveryError.noDirectChat
            }
            try GroupInviteDeliveryError.requireDirectPermission(relationship)
            guard directChatID == chatID else { throw SpeakingWriteError.unavailable }
        } else {
            try await requireSpeakingPermission(chatID: chatID, threadID: nil)
        }
        guard generation == requestGeneration, !Task.isCancelled else { throw CancellationError() }
        return .init(
            id: info.id, name: info.name, avatar: info.avatar, unreadCount: 0,
            archived: chat(id: info.id)?.archived ?? false, kind: info.kind, peer: info.peer,
            membershipMessagePolicy: info.membershipMessagePolicy)
    }

    func sendGroupInvite(body: SendGroupInviteBody, intendedRecipientUID: Int32? = nil) async throws
    {
        let requestGeneration = generation
        if let intendedRecipientUID {
            let destination = try await groupInviteDestination(peerUID: intendedRecipientUID)
            guard destination.id == body.destinationChatId else {
                throw SpeakingWriteError.unavailable
            }
        } else {
            _ = try await groupInviteDestination(chatID: body.destinationChatId)
        }
        _ = try await performGroupRequest(generation: requestGeneration) {
            try await apiClient.sendGroupInvite(body: body)
        }
    }

    func updateGroup(chatID: String, body: UpdateGroupBody) async throws -> GroupInfoResponse {
        let requestGeneration = generation
        return try await serializeGroupMutation(chatID: chatID) {
            guard self.generation == requestGeneration else { throw CancellationError() }
            self.groupInfoRevisions[chatID, default: 0] += 1
            self.membershipPolicyRevisions[chatID, default: 0] += 1
            self.conversationMessages.invalidateMembershipSnapshots(chatID: chatID)
            let revision = self.groupInfoRevisions[chatID, default: 0]
            let policyRevision = self.membershipPolicyRevisions[chatID, default: 0]
            var response = try await self.performGroupRequest(
                generation: requestGeneration, managedChatID: chatID
            ) {
                try await self.apiClient.updateGroup(chatID: chatID, body: body)
            }
            guard response.id == chatID else { throw APIError.unexpectedResponse }
            if self.groupInfoRevisions[chatID, default: 0] != revision {
                guard let current = self.groupInfoByChatID[chatID] else {
                    throw CancellationError()
                }
                response = response.withSpeakingState(
                    speakingMode: current.speakingMode, mySpeakingMode: current.mySpeakingMode,
                    effectiveSpeakingMode: current.effectiveSpeakingMode, myRole: current.myRole)
            }
            if self.membershipPolicyRevisions[chatID, default: 0] != policyRevision {
                response = response.withMembershipMessagePolicy(self.membershipPolicies[chatID])
            }
            let needsPolicyRefresh = self.groupInfoInvalidations.contains(chatID)
            self.acceptGroupInfo(response)
            if needsPolicyRefresh {
                self.groupInfoInvalidations.insert(chatID)
                self.scheduleRecovery(chatID: chatID, membershipOnly: true)
            }
            self.invalidateMembershipVisibility(chatID: chatID)
            self.invalidateChatList()
            return self.groupInfoByChatID[chatID] ?? response
        }
    }

    func groupAvatarUpload(
        chatID: String, filename: String, contentType: String, size: Int64,
        width: Int, height: Int
    ) async throws -> GroupAvatarUpload {
        try await performGroupRequest(generation: generation, managedChatID: chatID) {
            try await apiClient.groupAvatarUpload(
                chatID: chatID, filename: filename,
                contentType: contentType, size: size, width: width, height: height)
        }
    }

    func groupInfo(chatID: String) async throws -> GroupInfoResponse {
        let requestGeneration = generation
        let revision = groupInfoRevisions[chatID, default: 0]
        let policyRevision = membershipPolicyRevisions[chatID, default: 0]
        groupInfoReadSequences[chatID, default: 0] += 1
        let readSequence = groupInfoReadSequences[chatID, default: 0]
        let response: GroupInfoResponse
        do {
            response = try await performGroupRequest(generation: requestGeneration) {
                try await apiClient.groupInfo(chatID: chatID)
            }
        } catch let error as APIError {
            if generation == requestGeneration, groupInfoRevisions[chatID, default: 0] == revision,
                groupInfoReadSequences[chatID, default: 0] == readSequence
            {
                switch error {
                case .http(status: 403, body: _), .http(status: 404, body: _),
                    .invalidResponse(statusCode: 403), .invalidResponse(statusCode: 404):
                    removeGroupFromLists(chatID: chatID)
                default: break
                }
            }
            throw error
        }
        guard response.id == chatID else { throw APIError.unexpectedResponse }
        if groupInfoRevisions[chatID, default: 0] != revision
            || groupInfoReadSequences[chatID, default: 0] != readSequence
            || membershipPolicyRevisions[chatID, default: 0] != policyRevision
        {
            guard let current = groupInfoByChatID[chatID] else { throw CancellationError() }
            return current
        }
        acceptGroupInfo(response)
        return response
    }

    /// A denied read is not proof of membership. Invalidate management without
    /// making an older denial override a more recent promotion or rejoin.
    private func denyGroupManagement(chatID: String, revision: Int, role: GroupRole?) {
        guard groupRoleRevisions[chatID, default: 0] == revision else { return }
        joinRequestInbox.remove(chatID)
        guard let info = groupInfoByChatID[chatID], info.kind == .group else {
            guard role == nil else { return }
            groupInfoRevisions[chatID, default: 0] &+= 1
            groupRoleRevisions[chatID, default: 0] &+= 1
            return
        }
        guard info.myRole != role else { return }
        let effective = effectiveSpeakingMode(
            group: info.speakingMode, personal: info.mySpeakingMode, role: role)
        var updated = info.withSpeakingState(
            speakingMode: info.speakingMode, mySpeakingMode: info.mySpeakingMode,
            effectiveSpeakingMode: effective, myRole: role)
        if let policy = info.membershipMessagePolicy, policy.canView,
            role == nil || policy.visibility != .members
        {
            updated = updated.withMembershipMessagePolicy(
                .init(visibility: policy.visibility, canView: false))
        }
        conversationMessages.invalidateMembershipSnapshots(chatID: chatID)
        acceptGroupInfo(updated)
        groupInfoInvalidations.insert(chatID)
    }

    private func requireMemberManagement(chatID: String, uid: Int32) throws {
        guard uid > 0, let account = currentUserProfile?.uid, account != uid,
            let info = groupInfoByChatID[chatID], info.kind == .group, info.myRole == .admin
        else { throw GroupMembersActionError.notAuthorized }
    }

    func profileMember(chatID: String, uid: Int32) async throws -> MemberResponse? {
        try requireMemberManagement(chatID: chatID, uid: uid)
        // The directory uses an exclusive ascending UID cursor, not a name search.
        let page = try await groupMembers(chatID: chatID, query: .init(limit: 1, after: uid - 1))
        guard page.canManageMembers, let member = page.members.first, member.uid == uid else {
            return nil
        }
        if let snapshot = memberSpeakingSnapshot(member, chatID: chatID),
            memberSpeakingModesByChatID[chatID]?[uid] != snapshot
        {
            acceptMemberSpeakingMode(snapshot)
        }
        return member
    }

    func groupMembers(chatID: String, query: ListMembersQuery) async throws -> ListMembersResponse {
        let requestGeneration = generation
        let revisions = memberSpeakingRevisions[chatID, default: [:]]
        let roleRevision = groupRoleRevisions[chatID, default: 0]
        let response: ListMembersResponse
        do {
            response = try await performGroupRequest(generation: requestGeneration) {
                try await apiClient.listMembers(chatID: chatID, query: query)
            }
        } catch let error as APIError {
            switch error {
            case .http(status: 403, body: _), .http(status: 404, body: _),
                .invalidResponse(statusCode: 403), .invalidResponse(statusCode: 404):
                denyGroupManagement(chatID: chatID, revision: roleRevision, role: nil)
            default: break
            }
            throw error
        }
        if !response.canManageMembers {
            denyGroupManagement(chatID: chatID, revision: roleRevision, role: .member)
        }
        // A directory read never writes authoritative role state. Reconcile
        // mutations and realtime changes that arrived while its page was in flight.
        var members = response.members
        for index in members.indices.reversed() {
            let member = members[index]
            guard
                (memberSpeakingRevisions[chatID]?[member.uid] ?? 0)
                    != revisions[member.uid, default: 0]
            else { continue }
            if let latest = memberSpeakingModesByChatID[chatID]?[member.uid] {
                members[index] = member.applying(latest)
            } else if member.uid != currentUserProfile?.uid {
                members.remove(at: index)
            }
        }
        return .init(
            members: members, nextCursor: response.nextCursor,
            canManageMembers: response.canManageMembers
                && groupInfoByChatID[chatID]?.myRole == .admin)
    }

    func updateGroupMemberRole(chatID: String, uid: Int32, role: GroupRole) async throws
        -> MemberResponse
    {
        let requestGeneration = generation
        return try await serializeGroupMutation(chatID: chatID) {
            guard self.generation == requestGeneration else { throw CancellationError() }
            try self.requireMemberManagement(chatID: chatID, uid: uid)
            let revision = self.memberSpeakingRevisions[chatID]?[uid] ?? 0
            let member = try await self.performGroupRequest(
                generation: requestGeneration, managedChatID: chatID
            ) {
                try await self.apiClient.updateGroupMemberRole(chatID: chatID, uid: uid, role: role)
            }
            guard member.uid == uid else { throw APIError.unexpectedResponse }
            if (self.memberSpeakingRevisions[chatID]?[uid] ?? 0) == revision {
                if let snapshot = self.memberSpeakingSnapshot(member, chatID: chatID) {
                    self.acceptMemberSpeakingMode(snapshot)
                } else {
                    self.memberSpeakingModesByChatID[chatID]?.removeValue(forKey: uid)
                    self.groupMemberChanges.send(.init(chatID: chatID, uid: uid, member: member))
                    self.groupInfoInvalidations.insert(chatID)
                    self.scheduleRecovery(chatID: chatID, membershipOnly: true)
                }
            }
            self.invalidateChatList()
            if let latest = self.memberSpeakingModesByChatID[chatID]?[uid] {
                return .init(
                    uid: uid, username: member.username, avatarUrl: member.avatarUrl,
                    role: latest.role, speakingMode: latest.speakingMode)
            }
            return member
        }
    }

    func removeGroupMember(chatID: String, uid: Int32, deleteMessages: MemberMessageRecall?)
        async throws
    {
        let requestGeneration = generation
        try await serializeGroupMutation(chatID: chatID) {
            guard self.generation == requestGeneration else { throw CancellationError() }
            try self.requireMemberManagement(chatID: chatID, uid: uid)
            try await self.performGroupRequest(generation: requestGeneration, managedChatID: chatID)
            {
                try await self.apiClient.removeGroupMember(
                    chatID: chatID, uid: uid, deleteMessages: deleteMessages)
            }
            self.memberSpeakingRevisions[chatID, default: [:]][uid, default: 0] &+= 1
            self.memberSpeakingModesByChatID[chatID]?.removeValue(forKey: uid)
            self.groupMemberChanges.send(.init(chatID: chatID, uid: uid, member: nil))
            self.invalidateChatList()
        }
    }

    func leaveGroup(chatID: String, uid: Int32) async throws {
        let requestGeneration = generation
        try await serializeGroupMutation(chatID: chatID) {
            guard self.generation == requestGeneration else { throw CancellationError() }
            try await self.performGroupRequest(generation: requestGeneration) {
                try await self.apiClient.removeGroupMember(
                    chatID: chatID, uid: uid, deleteMessages: nil)
            }
        }
        guard generation == requestGeneration else { throw CancellationError() }
        removeGroupFromLists(chatID: chatID)
    }

    @discardableResult
    func setNotificationSetting(chatID: String, request: UpdateNotificationSettingRequest)
        async throws
        -> ChatNotificationSettingResponse
    {
        let requestGeneration = generation
        return try await serializeGroupMutation(chatID: chatID) {
            guard self.generation == requestGeneration else { throw CancellationError() }
            let key = ConversationKey(chatID: chatID)
            self.beginLocalStateWrite(key)
            defer { self.finishLocalStateWrite(key, generation: requestGeneration) }
            self.notificationRevision += 1
            let revision = self.notificationRevision
            self.notificationVersions[chatID] = revision
            let previous = self.chat(id: chatID)
            if let previous {
                let override: Bool? =
                    switch request.mode {
                    case .inherit: nil
                    case .alwaysMuted: true
                    case .alwaysUnmuted: false
                    case .temporarilyMuted: previous.muteOverride
                    }
                let until =
                    request.mode == .temporarilyMuted
                    ? Date().addingTimeInterval(TimeInterval(request.durationSeconds ?? 0)) : nil
                let muted =
                    (until.map { $0 > Date() } ?? false)
                    || (override ?? self.state.notificationDefaults?.mutedByDefault(
                        kind: previous.kind) ?? false)
                self.acceptNotificationSetting(
                    .init(
                        chatId: chatID, kind: previous.kind, archived: previous.archived,
                        muteOverride: override, mutedUntil: until, isMuted: muted))
            }
            do {
                let response = try await self.performGroupRequest(generation: requestGeneration) {
                    try await self.apiClient.updateChatNotificationSetting(
                        chatID: chatID, request: request)
                }
                guard response.chatId == chatID else { throw APIError.unexpectedResponse }
                if self.notificationVersions[chatID] == revision {
                    self.acceptNotificationSetting(response)
                }
                return self.notificationSnapshots[chatID] ?? response
            } catch {
                if self.generation == requestGeneration,
                    self.notificationVersions[chatID] == revision,
                    let previous
                {
                    self.acceptNotificationSetting(
                        .init(
                            chatId: chatID, kind: previous.kind, archived: previous.archived,
                            muteOverride: previous.muteOverride, mutedUntil: previous.mutedUntil,
                            isMuted: previous.notificationMuted(
                                defaults: self.state.notificationDefaults)))
                }
                throw error
            }
        }
    }

    private func persistNotificationDefaults(_ settings: NotificationSettingsResponse) {
        historyCache?.submit { store, epoch in
            try await store.cacheListNotificationSettings(settings, epoch: epoch)
        }
    }

    func loadNotificationDefaults() async throws {
        defaultsLoadRequested = true
        guard !notificationDefaultsSaving else { return }
        if let defaultsLoadTask {
            try await defaultsLoadTask.value
            return
        }
        let requestGeneration = generation
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == requestGeneration { self.defaultsLoadTask = nil }
            }
            while self.defaultsLoadRequested, !self.notificationDefaultsSaving {
                self.defaultsLoadRequested = false
                let revision = self.defaultsRevision
                let response = try await self.performGroupRequest(generation: requestGeneration) {
                    try await self.apiClient.notificationSettings()
                }
                if self.notificationDefaultsSaving {
                    self.defaultsLoadRequested = true
                    return
                }
                guard revision == self.defaultsRevision else { continue }
                self.defaultsRevision += 1
                self.state.notificationDefaults = response
                self.unreadSync.applyDefaults(response)
                self.persistNotificationDefaults(response)
                self.notificationPreferenceChanges.send()
            }
        }
        defaultsLoadTask = task
        try await task.value
    }

    func setNotificationDefault(kind: ChatKind, muted: Bool) async throws {
        guard !notificationDefaultsSaving else { return }
        notificationDefaultsSaving = true
        let requestGeneration = generation
        defaultsRevision += 1
        let revision = defaultsRevision
        let previous = state.notificationDefaults
        if let previous {
            state.notificationDefaults = .init(
                muteGroupChatsByDefault: kind == .group ? muted : previous.muteGroupChatsByDefault,
                muteDirectChatsByDefault: kind == .dm ? muted : previous.muteDirectChatsByDefault)
        }
        defer {
            if generation == requestGeneration {
                notificationDefaultsSaving = false
                wakeListSyncAfterMutation()
                if defaultsLoadRequested {
                    Task { try? await loadNotificationDefaults() }
                }
            }
        }
        do {
            let response = try await performGroupRequest(generation: requestGeneration) {
                try await apiClient.updateNotificationSettings(.init(kind: kind, muted: muted))
            }
            guard defaultsRevision == revision else { return }
            state.notificationDefaults = response
            unreadSync.applyDefaults(response)
            persistNotificationDefaults(response)
            listStateRevision += 1
            notificationPreferenceChanges.send()
        } catch {
            if generation == requestGeneration, defaultsRevision == revision {
                state.notificationDefaults = previous
            }
            throw error
        }
    }

    func notificationExceptions(kind: ChatKind, after: String?) async throws
        -> NotificationExceptionsResponse
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.notificationExceptions(kind: kind, after: after)
        }
    }

    func clearNotificationExceptions(kind: ChatKind) async throws {
        let revision = notificationRevision
        let response = try await performGroupRequest(generation: generation) {
            try await apiClient.clearNotificationExceptions(kind: kind)
        }
        acceptClearedNotificationExceptions(response, before: revision)
    }

    private func acceptClearedNotificationExceptions(
        _ payload: NotificationExceptionsCleared, before revision: Int? = nil
    ) {
        for chatID in payload.chatIds {
            if let revision, notificationVersions[chatID, default: 0] > revision { continue }
            unreadSync.clearNotification(.init(chatId: chatID))
            notificationRevision += 1
            notificationVersions[chatID] = notificationRevision
            if let chat = chat(id: chatID) {
                acceptNotificationSetting(
                    .init(
                        chatId: chatID, kind: payload.kind, archived: chat.archived,
                        isMuted: state.notificationDefaults?.mutedByDefault(kind: payload.kind)
                            ?? false))
            } else if let previous = notificationSnapshots[chatID] {
                acceptNotificationSetting(
                    .init(
                        chatId: chatID, kind: payload.kind, archived: previous.archived,
                        isMuted: state.notificationDefaults?.mutedByDefault(kind: payload.kind)
                            ?? false))
            }
        }
        notificationPreferenceChanges.send()
    }

    private func acceptNotificationSetting(_ response: ChatNotificationSettingResponse) {
        unreadSync.setNotification(response)
        notificationSnapshots[response.chatId] = response
        if let current = chat(id: response.chatId) {
            // Notification snapshots must not roll back an independent archive mutation.
            install(
                current.withNotificationState(
                    mutedUntil: response.mutedUntil, muteOverride: response.muteOverride,
                    isMuted: response.isMuted, archived: current.archived))
        }
        listStateRevision += 1
        rowRevisions[.init(chatID: response.chatId), default: 0] += 1
        scheduleNotificationExpiry()
        notificationPreferenceChanges.send()
    }

    func searchMembers(chatID: String, query: ListMembersQuery) async throws -> [MemberResponse] {
        let response = try await groupMembers(chatID: chatID, query: query)
        return response.members
    }

    private func removeGroupFromLists(chatID: String) {
        if activeThreadBrowser == chatID { activeThreadBrowser = nil }
        if threadDiscovery.chatID == chatID { threadDiscovery.watch(nil) }
        joinRequestInbox.remove(chatID)
        historyCache?.revoke(chatID)
        unreadSync.revoke(chatID)
        deferredSyncPreviews = deferredSyncPreviews.filter { $0.key.chatID != chatID }
        syncCoveredChats.remove(chatID)
        pins.invalidate(chatID: chatID)
        pendingReadChatVersions[chatID, default: 0] += 1
        _ = historyCache?.accessPendingReads { try await $0.clearPendingReads(chatID: chatID) }
        confirmedReadCursors = confirmedReadCursors.filter { $0.key.chatID != chatID }
        pendingReadWakes = pendingReadWakes.filter { $0.chatID != chatID }
        invalidateSendPermissions(chatID: chatID)
        conversationMessages.changes.send(.syncHistoryInvalidated(chatID: chatID, purge: true))
        confirmedThreadRoots.removeAll()
        groupInfoRevisions[chatID, default: 0] += 1
        membershipPolicyRevisions[chatID, default: 0] += 1
        conversationMessages.invalidateMembershipSnapshots(chatID: chatID)
        groupRoleRevisions[chatID, default: 0] &+= 1
        groupInfoByChatID.removeValue(forKey: chatID)
        memberSpeakingModesByChatID.removeValue(forKey: chatID)
        groupInfoInvalidations.remove(chatID)
        chatAccessInvalidations.send(chatID)
        state.chats.removeAll { $0.id == chatID }
        state.archivedChats.removeAll { $0.id == chatID }
        state.threads.removeAll { $0.chatId == chatID }
        state.archivedThreads.removeAll { $0.chatId == chatID }
        conversationReadStates = conversationReadStates.filter { $0.key.chatID != chatID }
        for key in rowRevisions.keys where key.chatID == chatID {
            rowRevisions[key, default: 0] += 1
        }
        for key in membershipStates.keys where key.chatID == chatID {
            cacheMembership(.init(subscribed: false, archived: false), key: key)
        }
        membershipRevision += 1
        recoveryTasks.removeValue(forKey: chatID)?.cancel()
        recoveryDirty.remove(chatID)
        // Fences in-flight snapshots before the next refresh can observe the leave.
        invalidateChatList()
    }

    func forwardDestinationChats(query: ListChatsQuery) async throws -> ListChatsResponse {
        try await performGroupRequest(generation: generation) {
            try await apiClient.listChats(query: query)
        }
    }

    func chatAttachments(
        chatID: String, kind: ChatAttachmentKind, before: MessageID?, threadID: String? = nil
    )
        async throws -> ListChatAttachmentsResponse
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.listChatAttachments(
                chatID: chatID, kind: kind, before: before, threadID: threadID)
        }
    }

    func browseChatThreads(chatID: String, order: ThreadOrder, cursor: String?) async throws
        -> ListChatThreadsResponse
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.listChatThreads(
                chatID: chatID,
                query: .init(limit: 50, cursor: cursor, order: order, includeLastReply: true))
        }
    }

    func threadParticipants(chatID: String, threadID: String, cursor: Int32?) async throws
        -> ListThreadParticipantsResponse
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.listThreadParticipants(
                chatID: chatID, threadID: threadID, query: .init(limit: 100, cursor: cursor))
        }
    }

    func isPublishedReadTarget(_ message: MessageResponse) -> Bool {
        outgoingQueue.forwardPlaceholderReason(for: message, merging: false) == nil
    }

    func forwardSourceMessage(chatID: String, messageID: MessageID) async throws -> MessageResponse
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.getMessage(chatID: chatID, messageID: messageID)
        }
    }

    func forwardedMessages(chatID: String, messageID: MessageID, bundleID: String? = nil)
        async throws -> ForwardedMessagesResponse
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.getForwardedMessages(
                chatID: chatID, messageID: messageID, bundleID: bundleID)
        }
    }

    func savedForwardedMessages(savedMessageID: String, bundleID: String? = nil)
        async throws -> ForwardedMessagesResponse
    {
        try await performGroupRequest(generation: generation) {
            try await apiClient.getSavedForwardedMessages(
                savedMessageID: savedMessageID, bundleID: bundleID)
        }
    }

    func fetchMessages(chatID: String, query: ListMessagesQuery = .init()) async throws
        -> TimelinePage
    {
        try await fetchMessages(chatID: chatID, query: query, ignoringPath: false)
    }

    func fetchMessages(chatID: String, query: ListMessagesQuery, ignoringPath: Bool) async throws
        -> TimelinePage
    {
        guard networkAuthorized && (ignoringPath || canFetchHistory),
            historyCache?.accessRevoked(chatID) != true
        else { throw CancellationError() }
        let requestGeneration = generation
        let cacheRevision = historyCache?.revision
        let tracksVisibility =
            query.threadID == nil
            && chat(id: chatID)?.kind != .dm && groupInfoByChatID[chatID]?.kind != .dm
            && !timelines.values.contains {
                $0.value?.chatID == chatID && $0.value?.isGroupChat == false
            }
        do {
            while true {
                try Task.checkCancellation()
                if tracksVisibility, membershipSettingsWrites > 0 {
                    _ = try await serializeGroupMutation(chatID: "\0membership-settings") {}
                }
                guard generation == requestGeneration,
                    networkAuthorized && (ignoringPath || canFetchHistory),
                    historyCache?.accessRevoked(chatID) != true
                else { throw CancellationError() }
                let settingsRevision = membershipSettingsRevision
                let policyRevision = membershipPolicyRevisions[chatID, default: 0]
                let attempt = syncConnection?.attempt
                let loaded: TimelinePage
                if let synced = try await fetchSyncPage(chatID: chatID, query: query) {
                    loaded = synced
                } else {
                    loaded = try await .init(
                        response: apiClient.listMessages(chatID: chatID, query: query))
                }
                let response = loaded.response
                try Task.checkCancellation()
                guard generation == requestGeneration, historyCache?.revision == cacheRevision,
                    loaded.at == nil || syncConnection?.attempt == attempt,
                    networkAuthorized && (ignoringPath || canFetchHistory),
                    historyCache?.accessRevoked(chatID) != true
                else { throw CancellationError() }
                if tracksVisibility {
                    guard membershipSettingsRevision == settingsRevision,
                        membershipSettingsWrites == 0,
                        membershipPolicyRevisions[chatID, default: 0] == policyRevision
                    else { continue }
                }
                if membershipSettingsRevision == settingsRevision, membershipSettingsWrites == 0,
                    let settings = response.chatSettings
                {
                    acceptChatSettings(settings)
                }
                if query.threadID == nil, let policy = response.membershipMessagePolicy {
                    acceptMembershipPolicy(policy, chatID: chatID)
                }
                deniedReadScopes.remove(.init(chatID: chatID, threadID: query.threadID))
                let acceptedSettingsRevision = membershipSettingsRevision
                let acceptedPolicyRevision = membershipPolicyRevisions[chatID, default: 0]
                var suppressedIndices = Set<Int>()
                for (index, message) in response.messages.enumerated() {
                    if message.isDeleted, message.chatId == chatID {
                        discardDeletedReadTargets(chatID: chatID, ids: [message.id])
                    }
                    let disposition =
                        message.isDeleted
                        ? await outgoingQueue.acceptDeletion(
                            message, cacheHistory: loaded.at == nil)
                        : await outgoingQueue.acceptAcknowledgement(
                            message, cacheHistory: loaded.at == nil)
                    guard generation == requestGeneration, historyCache?.revision == cacheRevision,
                        loaded.at == nil || syncConnection?.attempt == attempt,
                        networkAuthorized && (ignoringPath || canFetchHistory),
                        historyCache?.accessRevoked(chatID) != true
                    else { throw CancellationError() }
                    if disposition == .suppress { suppressedIndices.insert(index) }
                }
                if tracksVisibility {
                    guard membershipSettingsRevision == acceptedSettingsRevision,
                        membershipPolicyRevisions[chatID, default: 0] == acceptedPolicyRevision,
                        membershipSettingsWrites == 0
                    else { continue }
                }
                let isGroupRoot =
                    query.threadID == nil
                    && (response.membershipMessagePolicy != nil
                        || chat(id: chatID)?.kind == .group
                        || groupInfoByChatID[chatID]?.kind == .group)
                let hidesMembership =
                    isGroupRoot
                    && conversationMessages.hidesMembershipMessages(chatID: chatID)
                // A later receipt in this page may redact a reply in an earlier record.
                var visibleMessages: [MessageResponse]?
                for (index, message) in response.messages.enumerated() {
                    let suppressed = suppressedIndices.contains(index)
                    let projection = suppressed ? nil : deletedContentProjection(message)
                    if visibleMessages == nil, suppressed || projection != nil {
                        visibleMessages = Array(response.messages[..<index])
                    }
                    if !suppressed { visibleMessages?.append(projection ?? message) }
                }
                guard visibleMessages != nil || hidesMembership else { return loaded }
                let messages = visibleMessages ?? response.messages
                let visible = ListMessagesResponse(
                    messages: hidesMembership
                        ? messages.filter { $0.systemKind?.isMembership != true } : messages,
                    olderCursor: response.olderCursor, newerCursor: response.newerCursor,
                    nextCursor: response.nextCursor, prevCursor: response.prevCursor,
                    membershipMessagePolicy: response.membershipMessagePolicy,
                    chatSettings: response.chatSettings)
                return .init(response: visible, journalFloor: loaded.journalFloor, at: loaded.at)
            }
        } catch {
            guard generation == requestGeneration else { throw CancellationError() }
            if case APIError.invalidToken = error { await onInvalidToken() }
            throw error
        }
    }

    /// A mature, actually visible server row can be recorded with no usable
    /// path. Only a server acknowledgement updates the confirmed read cursor.
    func recordAutomaticRead(_ key: ConversationKey, target: MessageID) async throws {
        if key.threadID == target.description { return }
        try Task.checkCancellation()
        let write = AutomaticRead(
            target: target, chatVersion: pendingReadChatVersions[key.chatID, default: 0],
            version: pendingReadVersions[key, default: 0], networkVersion: readNetworkVersion)
        guard readIntentIsCurrent(key, write) else { throw CancellationError() }
        let base = confirmedReadCursors[key]
        guard base.map({ target > $0 }) ?? true else {
            let scope = AppDiagnostics.scope(chatID: key.chatID, threadID: key.threadID)
            AppDiagnostics.shared.record(
                .timeline,
                "\(scope) read skipped confirmed=\(AppDiagnostics.message(base)) target=\(AppDiagnostics.message(target))"
            )
            return
        }
        // A freshly visible server row doesn't need cache IO or preflight GETs.
        // The existing sender serializes acknowledgements only within this scope.
        let current = generation
        let attemptedOnline = canFetchHistory && foregroundActive
        if attemptedOnline {
            do {
                try await markRead(
                    chatID: key.chatID, threadID: key.threadID, messageID: target, automatic: write)
                return
            } catch {
                if !Self.isTransientReadFailure(error)
                    && !(error is CancellationError && readNetworkVersion != write.networkVersion)
                {
                    await handleReadTargetFailure(
                        error, key: key, intent: write, generation: current)
                    throw error
                }
                guard historyCache != nil else { throw error }
            }
        }
        // The action in flight blocks new sends, but only an accepted rewind
        // invalidates this already-observed intent. Submitting the save here
        // orders it ahead of any subsequent rewind/deletion on the cache queue.
        guard generation == current, readIntentIsCurrent(key, write, allowingPendingUnread: true)
        else { throw CancellationError() }
        if let cursor = confirmedReadCursors[key], cursor >= target { return }
        guard
            let save = historyCache?.accessPendingReads({
                try await $0.recordPendingRead(key, base: base, target: target)
            })
        else { throw CancellationError() }
        let recording = try await save.value
        guard generation == current, readIntentIsCurrent(key, write)
        else { throw CancellationError() }
        let scope = AppDiagnostics.scope(chatID: key.chatID, threadID: key.threadID)
        AppDiagnostics.shared.record(
            .timeline, "\(scope) read queued target=\(AppDiagnostics.message(target))")
        // A path transition may have started its sweep before this save landed.
        // On the same healthy path, leave transient failures for the next wake.
        if recording != .unchanged, canFetchHistory,
            !attemptedOnline || write.networkVersion != readNetworkVersion
        {
            pendingReadWakes.insert(key)
            startPendingReadWorker()
        }
    }

    @discardableResult
    func replayPendingReads() -> Task<Void, Never>? {
        guard canFetchHistory, foregroundActive, historyCache?.isAvailable == true,
            unreadSync.mode != .pending,
            !unreadSyncConfirmedForAccount || unreadSync.mode == .active
                || unreadSync.mode == .legacy
        else {
            return nil
        }
        if pendingReadSweepVersion != readNetworkVersion { pendingReadSweepRequested = true }
        startPendingReadWorker()
        return pendingReadTask
    }

    private func startPendingReadWorker() {
        guard pendingReadTask == nil, canFetchHistory, foregroundActive,
            let historyCache, historyCache.isAvailable
        else { return }
        let current = generation
        pendingReadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == current {
                    pendingReadTask = nil
                    pendingReadSweepVersion = nil
                }
            }
            while generation == current, canFetchHistory, foregroundActive, !Task.isCancelled {
                if pendingReadSweepRequested {
                    pendingReadSweepRequested = false
                    pendingReadSweepVersion = readNetworkVersion
                    let scan = historyCache.accessPendingReads { try await $0.pendingReads() }
                    if let rows = try? await scan?.value, generation == current {
                        pendingReadWakes.formUnion(rows.lazy.map(\.key))
                    }
                }
                guard generation == current, canFetchHistory, foregroundActive,
                    let key = pendingReadWakes.popFirst()
                else { return }
                await replayPendingRead(key, cache: historyCache, generation: current)
            }
        }
    }

    private func replayPendingRead(
        _ key: ConversationKey, cache: AccountHistoryCache, generation current: Int
    ) async {
        let version = pendingReadVersions[key, default: 0]
        let chatVersion = pendingReadChatVersions[key.chatID, default: 0]
        let networkVersion = readNetworkVersion
        let lookup = cache.accessPendingReads { try await $0.pendingRead(key) }
        guard let pending = try? await lookup?.value else { return }
        guard generation == current else { return }
        if conversationMessages.deletedMessageIDs(chatID: key.chatID).contains(pending.target) {
            discardReadTarget(key, target: pending.target)
            return
        }
        let intent = AutomaticRead(
            target: pending.target, chatVersion: chatVersion, version: version,
            networkVersion: networkVersion)
        guard canSendReadIntent(key, intent, generation: current) else { return }
        let fresh: ReadStateResponse
        do {
            fresh = try await fetchConversationReadState(
                chatID: key.chatID, threadID: key.threadID, ignoringWatch: true, requireFresh: true)
        } catch {
            guard canSendReadIntent(key, intent, generation: current) else { return }
            switch Self.readHTTPStatus(error) {
            case 403: removeGroupFromLists(chatID: key.chatID)
            case 400, 404: discardReadTarget(key, target: pending.target)
            default: break
            }
            return
        }
        guard canSendReadIntent(key, intent, generation: current) else { return }
        let cursor = fresh.lastReadMessageId
        if let cursor, cursor >= pending.target {
            clearPendingRead(key, through: cursor)
            return
        }
        if let base = pending.base, cursor.map({ $0 < base }) ?? true {
            discardReadTarget(key, target: pending.target)
            return
        }
        // The read endpoints accept a deleted identity. Revalidate the saved
        // target itself rather than advancing to a different message.
        do {
            let message = try await performGroupRequest(generation: current) {
                try await apiClient.getMessage(chatID: key.chatID, messageID: pending.target)
            }
            guard message.chatId == key.chatID, message.id == pending.target,
                message.replyRootId == key.threadID, !message.isDeleted
            else { throw InvalidAutomaticReadTarget() }
        } catch {
            await handleReadTargetFailure(error, key: key, intent: intent, generation: current)
            return
        }
        let latest = cache.accessPendingReads { try await $0.pendingRead(key) }
        guard let value = try? await latest?.value, value == pending,
            canSendReadIntent(key, intent, generation: current)
        else { return }
        do {
            try await markRead(
                chatID: key.chatID, threadID: key.threadID, messageID: pending.target,
                automatic: intent)
        } catch {
            await handleReadTargetFailure(error, key: key, intent: intent, generation: current)
        }
    }

    private struct InvalidAutomaticReadTarget: Error {}

    private static func readHTTPStatus(_ error: Error) -> Int? {
        switch error {
        case APIError.http(let status, _), APIError.invalidResponse(let status): status
        default: nil
        }
    }

    private static func isTransientReadFailure(_ error: Error) -> Bool {
        switch error {
        case APIError.transport, APIError.unavailable, APIError.retryableHTTP:
            return true
        default:
            guard let status = readHTTPStatus(error) else { return false }
            return status == 408 || status == 429 || (500...599).contains(status)
        }
    }

    private func handleReadTargetFailure(
        _ error: Error, key: ConversationKey, intent: AutomaticRead, generation current: Int
    ) async {
        guard generation == current, networkAuthorized, readIntentIsCurrent(key, intent) else {
            return
        }
        let status = Self.readHTTPStatus(error)
        if status == 403 {
            removeGroupFromLists(chatID: key.chatID)
        } else if status == 400 || status == 404 || error is InvalidAutomaticReadTarget {
            discardReadTarget(key, target: intent.target)
            if canFetchHistory {
                _ = try? await fetchConversationReadState(
                    chatID: key.chatID, threadID: key.threadID, ignoringWatch: true,
                    requireFresh: true)
            }
        }
    }

    private func readIntentIsCurrent(
        _ key: ConversationKey, _ intent: AutomaticRead, allowingPendingUnread: Bool = false
    ) -> Bool {
        pendingReadVersions[key, default: 0] == intent.version
            && pendingReadChatVersions[key.chatID, default: 0] == intent.chatVersion
            && (allowingPendingUnread || pendingListActions[key] != .markUnread)
            && historyCache?.accessRevoked(key.chatID) != true
            && !deniedReadScopes.contains(key)
            && !conversationMessages.deletedMessageIDs(chatID: key.chatID).contains(intent.target)
    }

    private func canSendReadIntent(
        _ key: ConversationKey, _ intent: AutomaticRead, generation current: Int
    ) -> Bool {
        generation == current && canFetchHistory && foregroundActive && !Task.isCancelled
            && readNetworkVersion == intent.networkVersion && readIntentIsCurrent(key, intent)
    }

    private func clearPendingRead(_ key: ConversationKey, through target: MessageID? = nil) {
        _ = historyCache?.accessPendingReads { try await $0.clearPendingRead(key, through: target) }
    }

    private func discardReadTarget(_ key: ConversationKey, target: MessageID) {
        _ = historyCache?.accessPendingReads {
            try await $0.clearPendingReadTarget(key, target: target)
        }
    }

    private func discardDeletedReadTargets(chatID: String, ids: Set<MessageID>) {
        let newIDs = ids.subtracting(conversationMessages.deletedMessageIDs(chatID: chatID))
        guard !newIDs.isEmpty else { return }
        conversationMessages.redactPendingReplies(newIDs, chatID: chatID)
        _ = historyCache?.accessPendingReads {
            try await $0.clearPendingReadTargets(chatID: chatID, ids: newIDs)
        }
    }

    private func invalidatePendingRead(_ key: ConversationKey) {
        pendingReadVersions[key, default: 0] += 1
        pendingReadWakes.remove(key)
        clearPendingRead(key)
    }

    func searchMessages(chatID: String, query: SearchMessagesQuery) async throws
        -> SearchMessagesResponse
    {
        try await performSearchRequest { _ in
            try await apiClient.searchMessages(chatID: chatID, query: query)
        }
    }

    func searchFilteredMessages(query: FilteredSearchMessagesQuery) async throws
        -> SearchMessagesResponse
    {
        try await performSearchRequest { _ in
            try await apiClient.searchFilteredMessages(query: query)
        }
    }

    func searchChats(query: String?) async throws -> SearchChatsResponse {
        try await performSearchRequest { _ in
            try await apiClient.searchChats(query: query)
        }
    }

    private func performSearchRequest<Result>(
        _ operation: (Int) async throws -> Result
    ) async throws -> Result {
        let requestGeneration = generation
        try Task.checkCancellation()
        do {
            let response = try await operation(requestGeneration)
            try Task.checkCancellation()
            guard generation == requestGeneration else { throw CancellationError() }
            return response
        } catch {
            guard generation == requestGeneration else { throw CancellationError() }
            if case APIError.invalidToken = error { await onInvalidToken() }
            throw error
        }
    }

    func markRead(chatID: String, threadID: String?, messageID: MessageID) async throws {
        try await markRead(chatID: chatID, threadID: threadID, messageID: messageID, automatic: nil)
    }

    private func markRead(
        chatID: String, threadID: String?, messageID: MessageID, automatic: AutomaticRead?
    ) async throws {
        guard networkAuthorized else { throw CancellationError() }
        try Task.checkCancellation()
        if threadID == messageID.description { return }
        let requestGeneration = generation
        let key = ConversationKey(chatID: chatID, threadID: threadID)
        if let automatic, !canSendReadIntent(key, automatic, generation: requestGeneration) {
            throw CancellationError()
        }
        // Share an in-flight acknowledgement, then recheck authoritative progress.
        // A failure remains a failure, never a speculative read watermark.
        while let acknowledgement = readAcknowledgements[key] {
            if let cursor = automatic == nil
                ? conversationReadStates[key]?.lastReadMessageId : confirmedReadCursors[key],
                cursor >= messageID
            {
                if let confirmed = confirmedReadCursors[key] {
                    clearPendingRead(key, through: confirmed)
                }
                return
            }
            do {
                try await acknowledgement.task.value
            } catch {
                guard generation == requestGeneration else { throw CancellationError() }
                // A newer unread intent supersedes this operation, not a new
                // caller waiting to reread from that reset baseline.
                if acknowledgement.resetVersion == readResetVersions[key, default: 0] {
                    throw error
                }
            }
            try Task.checkCancellation()
            guard generation == requestGeneration else { throw CancellationError() }
        }
        if let automatic, !canSendReadIntent(key, automatic, generation: requestGeneration) {
            throw CancellationError()
        }
        if let cursor = automatic == nil
            ? conversationReadStates[key]?.lastReadMessageId : confirmedReadCursors[key],
            cursor >= messageID
        {
            if let confirmed = confirmedReadCursors[key] {
                clearPendingRead(key, through: confirmed)
            }
            return
        }
        advanceReadStateVersion(for: key)
        rowRevisions[key, default: 0] += 1
        let token = readStateVersion
        let resetVersion = readResetVersions[key, default: 0]
        let task = Task {
            try await self.performReadAcknowledgement(
                key: key, messageID: messageID, token: token, resetVersion: resetVersion,
                generation: requestGeneration, automatic: automatic)
        }
        readAcknowledgements[key] = .init(
            token: token, requestedCursor: messageID, resetVersion: resetVersion, task: task)
        try await task.value
    }

    private func performReadAcknowledgement(
        key: ConversationKey, messageID: MessageID, token: Int, resetVersion: Int,
        generation requestGeneration: Int, automatic: AutomaticRead?
    ) async throws {
        defer {
            if generation == requestGeneration, readAcknowledgements[key]?.token == token {
                readAcknowledgements.removeValue(forKey: key)
                wakeListSyncAfterMutation()
            }
        }
        do {
            try Task.checkCancellation()
            guard networkAuthorized, generation == requestGeneration,
                readResetVersions[key, default: 0] == resetVersion,
                automatic.map({ canSendReadIntent(key, $0, generation: requestGeneration) }) ?? true
            else { throw CancellationError() }
            let settingsRevision = membershipSettingsRevision
            let policyRevision = membershipPolicyRevisions[key.chatID, default: 0]
            let scope = AppDiagnostics.scope(chatID: key.chatID, threadID: key.threadID)
            AppDiagnostics.shared.record(
                .timeline, "\(scope) read request target=\(AppDiagnostics.message(messageID))")
            let usesSync = try await usingUnreadSync()
            guard generation == requestGeneration, networkAuthorized,
                readResetVersions[key, default: 0] == resetVersion,
                automatic.map({ canSendReadIntent(key, $0, generation: requestGeneration) }) ?? true
            else { throw CancellationError() }
            if usesSync {
                let thread = try activityThreadID(key.threadID)
                let scope = ConversationRef(chatId: key.chatID, threadId: thread)
                let attempt = unreadSync.connectionRevision
                let progress: AdvanceReadResponse
                do {
                    progress = try await apiClient.advanceRead(
                        conversation: scope, messageID: messageID)
                } catch {
                    if attempt == unreadSync.connectionRevision, Self.isTransientReadFailure(error)
                    {
                        unreadSync.invalidate(scope)
                    }
                    throw error
                }
                guard generation == requestGeneration, networkAuthorized else {
                    throw CancellationError()
                }
                guard attempt == unreadSync.connectionRevision else { throw APIError.unavailable }
                let accepted = unreadSync.personal(
                    .advanced(conversation: scope, progress: progress))
                unreadSync.flush()
                let cursor =
                    accepted
                    ? progress.lastReadMessageId : unreadSync.value(scope)?.lastReadMessageId
                if let cursor {
                    clearPendingRead(key, through: cursor)
                    onNotificationRead?(key, cursor)
                }
                return
            }
            let response: ReadStateResponse
            if let threadID = key.threadID {
                response = try await apiClient.markThreadRead(
                    chatID: key.chatID, threadID: threadID, messageID: messageID)
            } else {
                response = try await apiClient.markChatRead(
                    chatID: key.chatID, messageID: messageID)
            }
            guard networkAuthorized, generation == requestGeneration, unreadSync.mode != .active,
                readResetVersions[key, default: 0] == resetVersion,
                automatic.map({ readIntentIsCurrent(key, $0) }) ?? true
            else { throw CancellationError() }
            AppDiagnostics.shared.record(
                .timeline,
                "\(scope) read response cursor=\(AppDiagnostics.message(response.lastReadMessageId)) unread=\(response.unreadCount)"
            )
            if let cursor = response.lastReadMessageId { clearPendingRead(key, through: cursor) }
            if key.threadID == nil,
                membershipSettingsRevision != settingsRevision
                    || membershipPolicyRevisions[key.chatID, default: 0] != policyRevision
            {
                if let cursor = response.lastReadMessageId { onNotificationRead?(key, cursor) }
                fallbackConversationStates(key)
                return
            }
            let watchedThrough = readAcknowledgements[key]?.watchedThrough
            if let cursor = response.lastReadMessageId,
                let watchedThrough, watchedThrough >= cursor
            {
                // The ordered stream already acknowledged this write. Its later
                // counts (or a subsequent mark-unread) outrank this HTTP snapshot.
                onNotificationRead?(key, cursor)
                return
            }
            if let cursor = conversationReadStates[key]?.lastReadMessageId,
                let returnedCursor = response.lastReadMessageId, cursor > returnedCursor
            {
                onNotificationRead?(key, cursor)
                return
            }
            applyReadState(response, chatID: key.chatID, threadID: key.threadID)
            if let cursor = response.lastReadMessageId {
                readFences[key] = .init(
                    cursor: cursor, version: readStateVersion, watchRequestID: statesRequestID)
                onNotificationRead?(key, cursor)
                if readAcknowledgements[key]?.sawWatchedState == true {
                    reconcileReadFence(key)
                }
            }
        } catch {
            guard generation == requestGeneration else { throw CancellationError() }
            if case APIError.invalidToken = error { await onInvalidToken() }
            throw error
        }
    }

    private func advanceReadStateVersion(for key: ConversationKey) {
        readStateVersion += 1
        readStateVersions[key] = readStateVersion
    }

    /// Requests started before a read update retain that scope's current fields,
    /// while the rest of a list snapshot remains usable. A fresh authoritative
    /// request can end the temporary WS fence, including a remote mark-unread.
    private func resolveReadSnapshot(
        _ response: ReadStateResponse, key: ConversationKey, version: Int
    ) -> ReadStateResponse {
        if unreadSync.mode == .active {
            return unreadSync.value(unreadScope(key))?.readState ?? response
        }
        if readStateVersions[key, default: 0] > version,
            let cached = conversationReadStates[key]
        {
            return cached
        }
        if let fence = readFences[key], version >= fence.version {
            readFences.removeValue(forKey: key)
        }
        cacheReadState(response, key: key)
        return response
    }

    private func cacheReadState(
        _ response: ReadStateResponse, key: ConversationKey, resetWatermark: Bool = false,
        confirmsCursor: Bool = true
    ) {
        if confirmsCursor {
            let confirmed = confirmedReadCursors[key]
            let rewound =
                confirmed.map { previous in
                    response.lastReadMessageId.map { $0 < previous } ?? true
                } ?? false
            confirmedReadCursors[key] = response.lastReadMessageId
            if resetWatermark || rewound { invalidatePendingRead(key) }
        }
        guard response != conversationReadStates[key] || resetWatermark else { return }
        let previousCursor = conversationReadStates[key]?.lastReadMessageId
        let rewound =
            previousCursor.map { previous in
                response.lastReadMessageId.map { $0 < previous } ?? true
            } ?? false
        conversationReadStates[key] = response
        advanceReadStateVersion(for: key)
        if resetWatermark || rewound {
            readFences.removeValue(forKey: key)
            if resetWatermark || unreadSync.mode == .active || readAcknowledgements[key] == nil
                || readAcknowledgements[key].map({
                    guard let watched = $0.watchedThrough else { return false }
                    return watched >= $0.requestedCursor
                }) == true
            {
                readResetVersions[key, default: 0] += 1
            }
            for model in visibleTimelines()
            where model.chatID == key.chatID && model.threadID == key.threadID {
                model.resetReadWatermark(to: response.lastReadMessageId)
            }
        }
    }

    private func applyReadState(
        _ response: ReadStateResponse, chatID: String, threadID: String?,
        resetWatermark: Bool = false, confirmsCursor: Bool = true
    ) {
        let key = ConversationKey(chatID: chatID, threadID: threadID)
        cacheReadState(
            response, key: key, resetWatermark: resetWatermark, confirmsCursor: confirmsCursor)
        rowRevisions[key, default: 0] += 1
        if let threadID, let thread = thread(chatID: chatID, threadID: threadID) {
            install(thread.withReadState(response))
        } else if threadID == nil, let chat = chat(id: chatID) {
            install(chat.withReadState(response))
        }
        // A notification or new thread can be open without an active-list row.
        for model in visibleTimelines() where model.chatID == chatID && model.threadID == threadID {
            model.updateReadState(
                unreadCount: response.unreadCount, lastReadMessageID: response.lastReadMessageId)
            model.updateUnreadActivityState(
                unreadMentions: response.unreadMentions, unreadReactions: response.unreadReactions)
        }
    }

    func cancelRealtimeRecovery() {
        pins.cancelLoads()
        stateFallbackTask?.cancel()
        stateFallbackTask = nil
        fallbackKeys.removeAll()
        readFenceReconciliations.removeAll()
        cancelRowRepairs()
        refreshGeneration += 1
        for refresh in refreshTasks.values { refresh.task.cancel() }
        refreshTasks.removeAll()
        dirtyLists.removeAll()
        for list in ListKind.allCases {
            state[keyPath: list.refreshing] = false
            if state[keyPath: list.phase] == .loading { state[keyPath: list.phase] = .idle }
        }
        invalidationTask?.cancel()
        invalidationTask = nil
        recoveryGeneration += 1
        recoveryDirty.removeAll()
        fullSnapshotRecoveries.removeAll()
        for task in recoveryTasks.values { task.cancel() }
        recoveryTasks.removeAll()
    }

    func reset() {
        endMessageSyncAttempt()
        activeThreadBrowser = nil
        threadDiscovery.watch(nil)
        unreadSync.reset()
        unreadSyncConfirmedForAccount = false
        listDifferenceSupported = nil
        blockListRequest = nil
        pendingBlockChanges.removeAll()
        blockListRefreshFailed = false
        displayPreferences.activate(uid: nil)
        generation += 1
        resetProfileRequests()
        pendingReadTask?.cancel()
        pendingReadTask = nil
        pendingReadSweepRequested = false
        pendingReadSweepVersion = nil
        pendingReadWakes.removeAll()
        deniedReadScopes.removeAll()
        confirmedReadCursors.removeAll()
        pendingReadVersions.removeAll()
        pendingReadChatVersions.removeAll()
        sessionRevision += 1
        clearCachedListPresentation()
        messageStorageFull = false
        confirmedThreadRoots.removeAll()
        groupInfoByChatID.removeAll()
        memberSpeakingModesByChatID.removeAll()
        groupInfoRevisions.removeAll()
        groupInfoInvalidations.removeAll()
        groupInfoReadSequences.removeAll()
        groupSpeakingRevisions.removeAll()
        memberSpeakingRevisions.removeAll()
        groupRoleRevisions.removeAll()
        membershipPolicies.removeAll()
        membershipPolicyRevisions.removeAll()
        membershipSettingsRevision += 1
        membershipSettingsWrites = 0
        membershipChatSettings = nil
        messageUpdateError = nil
        notificationRevision += 1
        savedSendDecisions.removeAll()
        sendPermissionVersions.removeAll()
        sendPermissionPeers.removeAll()
        peerPermissionVersion &+= 1
        dispatchPermissionChecks.removeAll()
        notificationVersions.removeAll()
        notificationSnapshots.removeAll()
        defaultsRevision += 1
        notificationDefaultsSaving = false
        defaultsLoadTask?.cancel()
        defaultsLoadTask = nil
        defaultsLoadRequested = false
        notificationExpiryTask?.cancel()
        notificationExpiryTask = nil
        notificationExpiry = nil
        presenceConsumers.removeAll()
        presenceScope = PresenceScope()
        presenceScopeChanges.send(())
        clearPresence()
        clearConversationWatches()
        conversationConsumers.removeAll()
        conversationStateScope = []
        conversationStateScopeChanges.send(())
        conversationReadStates.removeAll()
        localStateWrites.removeAll()
        for acknowledgement in readAcknowledgements.values { acknowledgement.task.cancel() }
        readAcknowledgements.removeAll()
        readFences.removeAll()
        readStateVersions.removeAll()
        readResetVersions.removeAll()
        membershipStates.removeAll()
        membershipRevision += 1
        rowRevisions.removeAll()
        cancelQueuedGroupMutations()
        pendingListActions.removeAll()
        deletingMessageIDs.removeAll()
        listActionError = nil
        drafts.reset()
        outgoingRevisions.removeAll()
        pendingListPreviews.removeAll()
        listReadReceipts.reset()
        cancelRealtimeRecovery()
        reactions.reset()
        pins.reset()
        stickers.reset()
        savedMessages.reset()
        friendRequestInbox.reset()
        resetInviteCards()
        joinRequestInbox.setConnected(false)
        joinRequestInbox.setAccount(nil)
        joinRequestInbox.setAccount(currentUserProfile?.uid)
        // Local database recovery retains the profile and must allow a fresh inbox load.
        friendRequestInbox.setAccount(currentUserProfile?.uid)
        VoicePlaybackSession.shared.stop()
        VoicePlaybackController.stopAll()
        conversationMessages.reset()
        setRealtimeStatus(.idle)
        state = ChatState()
    }
}

extension ChatListItem {
    fileprivate var readState: ReadStateResponse {
        .init(
            lastReadMessageId: lastReadMessageId, unreadCount: unreadCount,
            unreadMentions: unreadMentions, unreadReactions: unreadReactions)
    }

    fileprivate func withReadState(_ response: ReadStateResponse) -> ChatListItem {
        guard response != readState else { return self }
        return ChatListItem(
            id: id, name: name, avatar: avatar, lastMessageAt: lastMessageAt,
            unreadCount: response.unreadCount, unreadMentions: response.unreadMentions,
            unreadReactions: response.unreadReactions,
            lastReadMessageId: response.lastReadMessageId,
            peerLastReadMessageId: peerLastReadMessageId,
            lastMessage: lastMessage, mutedUntil: mutedUntil, muteOverride: muteOverride,
            isMuted: isMuted, archived: archived, kind: kind, peer: peer,
            membershipMessagePolicy: membershipMessagePolicy, reactionsReadAt: reactionsReadAt)
    }

    fileprivate func withPreview(
        _ preview: MessagePreview?, preserveActivity: Bool = false
    ) -> ChatListItem {
        ChatListItem(
            id: id, name: name, avatar: avatar,
            lastMessageAt: preserveActivity ? lastMessageAt : preview?.createdAt,
            unreadCount: unreadCount, unreadMentions: unreadMentions,
            unreadReactions: unreadReactions, lastReadMessageId: lastReadMessageId,
            peerLastReadMessageId: peerLastReadMessageId,
            lastMessage: preview, mutedUntil: mutedUntil, muteOverride: muteOverride,
            isMuted: isMuted, archived: archived,
            kind: kind, peer: peer, membershipMessagePolicy: membershipMessagePolicy,
            reactionsReadAt: reactionsReadAt)
    }
}

extension ThreadListItem {
    fileprivate var readState: ReadStateResponse {
        .init(
            lastReadMessageId: lastReadMessageId, unreadCount: unreadCount,
            unreadMentions: unreadMentions, unreadReactions: unreadReactions)
    }

    fileprivate func withReadState(_ response: ReadStateResponse) -> ThreadListItem {
        guard response != readState else { return self }
        return ThreadListItem(
            chatId: chatId, chatName: chatName, chatAvatar: chatAvatar,
            threadRootMessage: threadRootMessage, peer: peer,
            lastReply: lastReply, replyCount: replyCount, lastReplyAt: lastReplyAt,
            unreadCount: response.unreadCount, unreadMentions: response.unreadMentions,
            unreadReactions: response.unreadReactions,
            lastReadMessageId: response.lastReadMessageId,
            peerLastReadMessageId: peerLastReadMessageId, chatKind: chatKind,
            subscribedAt: subscribedAt, archived: archived, reactionsReadAt: reactionsReadAt,
            isMuted: isMuted)
    }

    fileprivate func withActivity(
        root: MessagePreview? = nil, lastReply: MessagePreview? = nil,
        replyCount: Int64? = nil, lastReplyAt: Date? = nil
    ) -> ThreadListItem {
        ThreadListItem(
            chatId: chatId, chatName: chatName, chatAvatar: chatAvatar,
            threadRootMessage: root ?? threadRootMessage, peer: peer,
            lastReply: lastReply ?? self.lastReply, replyCount: replyCount ?? self.replyCount,
            lastReplyAt: lastReplyAt ?? self.lastReplyAt, unreadCount: unreadCount,
            unreadMentions: unreadMentions, unreadReactions: unreadReactions,
            lastReadMessageId: lastReadMessageId, peerLastReadMessageId: peerLastReadMessageId,
            chatKind: chatKind,
            subscribedAt: subscribedAt, archived: archived, reactionsReadAt: reactionsReadAt,
            isMuted: isMuted)
    }
}
