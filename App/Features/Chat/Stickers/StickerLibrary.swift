import ChahuaAPI
import Combine
import Foundation

/// Account-scoped sticker snapshots shared by the composer and timeline preview.
@MainActor
final class StickerLibrary: ObservableObject {
    @Published private(set) var packs: [StickerPackSummary] = []
    @Published private(set) var favorites: [MessageStickerResponse] = []
    @Published private(set) var packDetails: [String: StickerPackDetailResponse] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var loadingPackIDs = Set<String>()
    @Published private(set) var pendingMutationIDs = Set<String>()
    @Published private(set) var pinnedReactions = StickerPreferences.defaultPinnedReactions
    @Published private(set) var autoSortPacks = false
    @Published private(set) var autoSortFavorites = false
    @Published var error: String?
    @Published private(set) var discoveryPacks: [StickerPackDiscoveryItem] = []
    @Published private(set) var isDiscovering = false
    @Published private(set) var hasLoadedDiscovery = false
    @Published private(set) var discoveryError: String?
    @Published private(set) var discoveryCursor: Int?
    @Published private(set) var discoveryRecentWindowDays = 30
    @Published private(set) var discoveryRevision = 0
    @Published private(set) var reconnectRevision = 0
    @Published private(set) var discoveryPageRequest = false
    @Published private(set) var accountID: Int32?
    @Published private(set) var hasLoadedLibrary = false
    @Published private(set) var contentRevision = 0
    @Published private(set) var packRevisions: [String: Int] = [:]
    @Published private(set) var shortcuts: [String] = []
    private var shortcutExpiry = Date.distantPast
    @Published private(set) var loadingShortcuts = false
    private var subscriptionRevisions: [String: Int] = [:]
    private var discoveryUpdates: [String: StickerPackChangedPayload] = [:]
    private var refreshAgain = false

    private let apiClient: any ChahuaAPIClient
    var searchHistory: GlobalSearchHistoryStore?
    private let onInvalidToken: @MainActor @Sendable () async -> Void
    private var generation = 0
    private var messageStickerSaves: [String: MessageStickerResponse] = [:]
    private var uncertainMessageStickerSaves = Set<String>()
    private var discoveryRequestID = UUID()
    private var discoveryTask: Task<StickerPackDiscoveryResponse, Error>?
    private var discoveryQuery = ""
    private var discoverySort = StickerPackSort.trending
    private var displayedDiscoveryQuery = ""
    @Published private(set) var displayedDiscoverySort = StickerPackSort.trending
    private var discoverySubscriptionChanges: [String: Bool] = [:]
    private var discoveryDeletedIDs = Set<String>()
    private var preferences = StickerPreferences()
    private var ownedPackIDs = Set<String>()
    // Keep server order independently of the displayed preference order, including ties.
    private var serverPacks: [StickerPackSummary] = []
    private var packOrder: [String: Int64] = [:]
    private var favoriteOverrides: [String: Bool] = [:]
    private var serverFavoriteIDs: [String] = []
    private var subscriptionOverrides: [String: Bool] = [:]

    private var refreshTask: Task<Void, Never>?
    private var packTasks: [String: Task<StickerPackDetailResponse?, Never>] = [:]
    private var packLoadIDs: [String: UUID] = [:]
    private var orderRevision = 0
    // Successful mutations are replayed over an HTTP snapshot that began before them.
    private var refreshChanges: [Change] = []

    private enum Change {
        case favorite(MessageStickerResponse, Bool)
        case subscription(StickerPackSummary, Bool)
        case membership(StickerPackSubscriptionChange)
        case packChanged(StickerPackChangedPayload)
        case stickerEdited(String, MessageStickerResponse)
        case packCreated(StickerPackSummary)
        case packUpdated(StickerPackSummary)
        case packDeleted(String)
        case stickerAdded(packID: String, sticker: MessageStickerResponse)
        case stickerRemoved(packID: String, stickerID: String)
    }

    init(
        apiClient: any ChahuaAPIClient,
        onInvalidToken: @escaping @MainActor @Sendable () async -> Void
    ) {
        self.apiClient = apiClient
        self.onInvalidToken = onInvalidToken
    }

    func setAccount(_ accountID: Int32?) {
        guard self.accountID != accountID else { return }
        reset()
        self.accountID = accountID
        MessageReactionPreferences.setActiveAccount(accountID)
        guard let accountID else {
            preferences = StickerPreferences()
            pinnedReactions = StickerPreferences.defaultPinnedReactions
            autoSortPacks = false
            autoSortFavorites = false
            return
        }
        preferences = StickerPreferences.load(for: accountID)
        pinnedReactions = preferences.pinnedReactions
        autoSortPacks = preferences.autoSortPacks
        autoSortFavorites = preferences.autoSortFavorites
        sortFavorites()
    }

    func setPinnedReactions(_ reactions: [String]) {
        preferences.pinnedReactions = StickerPreferences.normalizedPinnedReactions(
            reactions.joined())
        pinnedReactions = preferences.pinnedReactions
        savePreferences()
        MessageReactionPreferences.pinnedReactionsDidChange()
    }

    func setAutoSortPacks(_ enabled: Bool) {
        guard autoSortPacks != enabled else { return }
        preferences.autoSortPacks = enabled
        autoSortPacks = enabled
        savePreferences()
    }

    func setAutoSortFavorites(_ enabled: Bool) {
        guard autoSortFavorites != enabled else { return }
        preferences.autoSortFavorites = enabled
        autoSortFavorites = enabled
        savePreferences()
        sortFavorites()
    }

    func recordFavoriteUse(_ sticker: MessageStickerResponse) {
        guard autoSortFavorites, favorites.contains(where: { $0.id == sticker.id }) else { return }
        preferences.favoriteOrder[sticker.id] = Self.currentTimestamp()
        savePreferences()
        sortFavorites()
    }

    func recordPackUse(_ packID: String) async {
        guard
            autoSortPacks,
            packs.prefix(StickerPreferences.automaticSortLimit).contains(where: { $0.id == packID })
        else { return }
        _ = await updatePackOrder([
            StickerPackOrderUpdate(
                stickerPackId: packID, lastUsedOn: Self.currentTimestamp(), isAutoSort: true)
        ])
    }

    /// Keeps known rows while replacing a query/ranking. Only mutations overlapping
    /// this read override its subscription snapshot; subsequent reads trust the server.
    func discover(query: String, sort: StickerPackSort, more: Bool = false) async {
        guard accountID != nil, !Task.isCancelled else { return }
        let query = StickerSearchTerms.limited(
            query.trimmingCharacters(in: .whitespacesAndNewlines), limitEmoji: false)
        if more {
            guard !isDiscovering, discoveryCursor != nil,
                query == discoveryQuery, sort == discoverySort
            else { return }
        }
        let offset = more ? discoveryCursor! : 0
        let refreshDepth =
            !more && query.isEmpty && query == displayedDiscoveryQuery
                && sort == displayedDiscoverySort
            ? discoveryCursor ?? discoveryPacks.count : 0
        let requestGeneration = generation
        let requestID = UUID()
        discoveryTask?.cancel()
        discoveryRequestID = requestID
        discoveryQuery = query
        discoverySort = sort
        discoveryPageRequest = more
        discoverySubscriptionChanges.removeAll()
        discoveryDeletedIDs.removeAll()
        discoveryUpdates.removeAll()
        if !more { discoveryCursor = nil }
        isDiscovering = true
        discoveryError = nil
        defer {
            if discoveryRequestID == requestID {
                discoveryTask = nil
                isDiscovering = false
            }
        }
        do {
            let apiClient = apiClient
            let task = Task {
                var page = try await apiClient.discoverStickerPacks(
                    query: query.isEmpty ? nil : query, sort: sort, limit: 20, offset: offset)
                guard page.hasMore, !page.packs.isEmpty, refreshDepth > page.packs.count else {
                    return page
                }
                // Restore all previously loaded rankings on reconnect, not just
                // the first screen. Offsets always count unfiltered server rows.
                var rows = page.packs
                repeat {
                    try Task.checkCancellation()
                    page = try await apiClient.discoverStickerPacks(
                        query: nil, sort: sort, limit: 20, offset: rows.count)
                    rows.append(contentsOf: page.packs)
                } while page.hasMore && !page.packs.isEmpty && rows.count < refreshDepth
                return StickerPackDiscoveryResponse(
                    packs: rows, hasMore: page.hasMore && !page.packs.isEmpty,
                    recentWindowDays: page.recentWindowDays, statsUpdatedAt: page.statsUpdatedAt)
            }
            discoveryTask = task
            let page = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try checkSession(requestGeneration)
            guard discoveryRequestID == requestID else { return }
            let incoming = page.packs.filter { !discoveryDeletedIDs.contains($0.id) }.map {
                var item = $0
                if let change = discoveryUpdates[item.id] { item = item.applying(change) }
                if let subscribed = discoverySubscriptionChanges[item.id] {
                    item.pack.isSubscribed = subscribed
                }
                return item
            }
            var rows = more ? discoveryPacks : []
            var positions = Dictionary(
                uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
            for item in incoming {
                if let index = positions[item.id] {
                    rows[index] = item
                } else {
                    positions[item.id] = rows.count
                    rows.append(item)
                }
            }
            discoveryPacks = rows
            // Advance by the unfiltered server count, not deduplicated visible rows.
            discoveryCursor =
                query.isEmpty && page.hasMore && !page.packs.isEmpty
                ? offset + page.packs.count : nil
            discoveryRecentWindowDays = page.recentWindowDays
            hasLoadedDiscovery = true
            if !more,
                query != displayedDiscoveryQuery || sort != displayedDiscoverySort
            {
                discoveryRevision += 1
            }
            displayedDiscoveryQuery = query
            displayedDiscoverySort = sort
        } catch {
            guard generation == requestGeneration, discoveryRequestID == requestID,
                !(error is CancellationError), !Task.isCancelled
            else { return }
            discoveryError = AppLanguage.localized("Couldn’t load sticker packs. Please try again.")
            if case APIError.invalidToken = error { await onInvalidToken() }
        }
    }

    func retryDiscovery() async {
        await discover(query: discoveryQuery, sort: discoverySort, more: discoveryPageRequest)
    }

    func cancelDiscovery() {
        discoveryRequestID = UUID()
        discoveryTask?.cancel()
        discoveryTask = nil
        isDiscovering = false
    }

    func refresh() async {
        guard !Task.isCancelled else { return }
        if let refreshTask {
            await refreshTask.value
            return
        }
        let requestGeneration = generation
        isLoading = true
        error = nil
        refreshChanges.removeAll()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == requestGeneration {
                    self.refreshTask = nil
                    self.isLoading = false
                    self.refreshChanges.removeAll()
                }
            }
            repeat {
                self.refreshAgain = false
                self.refreshChanges.removeAll(keepingCapacity: true)
                await self.loadLibrary(generation: requestGeneration)
            } while self.refreshAgain && self.generation == requestGeneration && !Task.isCancelled
        }
        refreshTask = task
        await task.value
    }

    func loadPack(_ id: String, force: Bool = false) async -> StickerPackDetailResponse? {
        guard !id.isEmpty, !Task.isCancelled else { return nil }
        if !force, let pack = serverPacks.first(where: { $0.id == id }),
            !pack.canBrowse(by: accountID)
        {
            return nil
        }
        let requestGeneration = generation
        if let task = packTasks[id] {
            let result = await task.value
            guard generation == requestGeneration, !Task.isCancelled else { return nil }
            return result.map(normalized)
        }
        if !force, let cached = packDetails[id] { return normalized(cached) }
        let requestID = UUID()
        packLoadIDs[id] = requestID
        loadingPackIDs.insert(id)
        error = nil
        let task = Task<StickerPackDetailResponse?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                if self.packLoadIDs[id] == requestID {
                    self.packLoadIDs.removeValue(forKey: id)
                    self.packTasks.removeValue(forKey: id)
                    self.loadingPackIDs.remove(id)
                }
            }
            do {
                try self.checkSession(requestGeneration)
                let response = try await self.apiClient.getStickerPack(id: id)
                try self.checkSession(requestGeneration)
                guard self.packLoadIDs[id] == requestID else { return nil }
                guard response.pack.id == id else { throw APIError.unexpectedResponse }
                let detail = self.normalized(response)
                guard detail.pack.canBrowse(by: self.accountID) else {
                    if self.serverPacks.contains(where: { $0.id == id }) {
                        self.replacePack(detail.pack)
                    }
                    self.packDetails[id] = nil
                    return nil
                }
                self.packDetails[id] = detail
                return detail
            } catch {
                if self.packLoadIDs[id] == requestID {
                    await self.report(
                        error, generation: requestGeneration,
                        message: AppLanguage.localized(
                            "Couldn’t load sticker pack. Please try again."))
                }
                return nil
            }
        }
        packTasks[id] = task
        let result = await task.value
        guard generation == requestGeneration, !Task.isCancelled else { return nil }
        return result.map(normalized)
    }

    func loadSticker(_ id: String) async -> StickerDetailResponse? {
        guard accountID != nil, !id.isEmpty, !Task.isCancelled else { return nil }
        let session = generation
        error = nil
        do {
            // Pack membership is viewer-specific and can disappear independently
            // of the sticker. Never reuse a previous preview's access decision.
            let response = try await apiClient.getSticker(id: id)
            try checkSession(session)
            guard response.sticker.id == id else { throw APIError.unexpectedResponse }
            return normalized(response)
        } catch {
            await report(
                error, generation: session,
                message: AppLanguage.localized("Couldn’t load sticker. Please try again."))
            return nil
        }
    }

    func isFavorite(_ sticker: MessageStickerResponse) -> Bool {
        if let override = favoriteOverrides[sticker.id] { return override }
        if hasLoadedLibrary { return false }
        return sticker.isFavorited ?? false
    }

    func isOwnedPack(_ id: String) -> Bool {
        ownedPackIDs.contains(id)
    }

    @discardableResult
    func toggleFavorite(_ sticker: MessageStickerResponse) async -> Bool {
        guard !sticker.id.isEmpty, !pendingMutationIDs.contains(sticker.id), !Task.isCancelled
        else { return false }
        let requestGeneration = generation
        let favorite = !isFavorite(sticker)
        pendingMutationIDs.insert(sticker.id)
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.remove(sticker.id) }
        }
        do {
            try await apiClient.setStickerFavorite(id: sticker.id, favorite: favorite)
            try checkSession(requestGeneration)
            favoriteOverrides[sticker.id] = favorite
            updateFavorite(sticker, favorite: favorite, in: &favorites)
            updateFavoriteServerOrder(sticker.id, favorite: favorite)
            if isLoading { refreshChanges.append(.favorite(sticker, favorite)) }
            sortFavorites()
            normalizeCaches()
            return true
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized(
                    "Couldn’t update favorite sticker. Please try again."))
            return false
        }
    }

    func setSubscribed(_ subscribed: Bool, pack: StickerPackSummary) async -> Bool {
        guard !pack.id.isEmpty, !isOwnedPack(pack.id), !pendingMutationIDs.contains(pack.id),
            !subscribed || (pack.deletedAt == nil && pack.visibility == .public), !Task.isCancelled
        else { return false }
        let requestGeneration = generation
        let subscriptionRevision = subscriptionRevisions[pack.id]
        pendingMutationIDs.insert(pack.id)
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.remove(pack.id) }
        }
        do {
            try await apiClient.setStickerPackSubscription(id: pack.id, subscribed: subscribed)
            try checkSession(requestGeneration)
            if subscriptionRevision != subscriptionRevisions[pack.id] {
                return subscriptionOverrides[pack.id] == subscribed
            }
            let current =
                packDetails[pack.id]?.pack ?? discoveryPacks.first { $0.id == pack.id }?.pack
                ?? pack
            subscriptionOverrides[pack.id] = subscribed
            updateDiscoverySubscription(pack.id, subscribed: subscribed)
            updateSubscription(current, subscribed: subscribed, in: &serverPacks)
            if subscribed {
                packOrder[pack.id] = Self.currentTimestamp()
            } else if current.deletedAt != nil || current.visibility == .private {
                invalidatePack(pack.id)
            }
            if isLoading { refreshChanges.append(.subscription(current, subscribed)) }
            contentRevision += 1
            sortPacks()
            normalizeCaches()
            return true
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized(
                    "Couldn’t update sticker pack subscription. Please try again."))
            return false
        }
    }

    func receive(_ payload: StickerPackOrderUpdatePayload) {
        guard accountID != nil else { return }
        setPackOrder(payload.order)
        guard let change = payload.subscription else { return }
        subscriptionRevisions[change.packId, default: 0] += 1
        applyMembership(change)
        if isLoading { refreshChanges.append(.membership(change)) }
        if change.isSubscribed, !serverPacks.contains(where: { $0.id == change.packId }) {
            // A membership event carries no summary. Re-read even if a snapshot is
            // already underway, since that snapshot may predate the subscription.
            requestRefresh()
        }
    }

    private func applyMembership(_ change: StickerPackSubscriptionChange) {
        let id = change.packId
        let subscribed = change.isSubscribed
        subscriptionOverrides[id] = subscribed
        updateDiscoverySubscription(id, subscribed: subscribed)
        if subscribed {
            if let pack = serverPacks.first(where: { $0.id == id }) ?? packDetails[id]?.pack
                ?? discoveryPacks.first(where: { $0.id == id })?.pack
            {
                updateSubscription(pack, subscribed: true, in: &serverPacks)
            }
        } else {
            let pack = serverPacks.first { $0.id == id } ?? packDetails[id]?.pack
            serverPacks.removeAll { $0.id == id }
            ownedPackIDs.remove(id)
            if pack?.deletedAt != nil || pack?.visibility == .private { invalidatePack(id) }
        }
        if let detail = packDetails[id] { packDetails[id] = normalized(detail) }
        sortPacks()
        contentRevision += 1
    }

    func receive(_ change: StickerPackChangedPayload) {
        guard accountID != nil else { return }
        applyPackChange(change)
        if isLoading { refreshChanges.append(.packChanged(change)) }
        if change.contentChanged && (!favorites.isEmpty || isLoading) { requestRefresh() }
    }

    private func applyPackChange(_ change: StickerPackChangedPayload) {
        let id = change.packId
        let index = serverPacks.firstIndex { $0.id == id }
        let current =
            index.map { serverPacks[$0] } ?? packDetails[id]?.pack
            ?? discoveryPacks.first { $0.id == id }?.pack
        if let current, change.updatedAt < current.updatedAt { return }
        if isDiscovering { discoveryUpdates[id] = change }
        if change.deleted || change.visibility == .private || change.stickerCount == 0 {
            discoveryDeletedIDs.insert(id)
            discoveryPacks.removeAll { $0.id == id }
        } else if let row = discoveryPacks.firstIndex(where: { $0.id == id }) {
            discoveryPacks[row] = discoveryPacks[row].applying(change)
        }
        if change.deleted && (current?.ownerUid == accountID || current?.isSubscribed != true) {
            removePack(id)
            return
        }
        if let index {
            serverPacks[index] = serverPacks[index].applying(change)
            sortPacks()
        }
        if change.contentChanged || change.visibility != current?.visibility || packTasks[id] != nil
        {
            invalidatePack(id)
        } else if let detail = packDetails[id] {
            packDetails[id] = .init(pack: detail.pack.applying(change), stickers: detail.stickers)
        }
    }

    private func invalidatePack(_ id: String) {
        packTasks.removeValue(forKey: id)?.cancel()
        packLoadIDs.removeValue(forKey: id)
        loadingPackIDs.remove(id)
        packDetails.removeValue(forKey: id)
        contentRevision += 1
        packRevisions[id] = contentRevision
    }

    private func reconcileDetails() {
        for (id, detail) in packDetails {
            let summary = serverPacks.first { $0.id == id } ?? normalized(detail.pack)
            if !summary.canBrowse(by: accountID) || summary.updatedAt > detail.pack.updatedAt {
                invalidatePack(id)
            }
        }
        for index in discoveryPacks.indices {
            let current = discoveryPacks[index].pack
            let updated = normalized(current)
            if current.isSubscribed != updated.isSubscribed { discoveryPacks[index].pack = updated }
        }
    }

    func recoverAfterReconnect() {
        reconnectRevision += 1
        guard accountID != nil, hasLoadedLibrary || isLoading else { return }
        for id in Set(packDetails.keys).union(packTasks.keys) { invalidatePack(id) }
        contentRevision += 1
        requestRefresh()
    }

    private func requestRefresh() {
        if isLoading {
            refreshAgain = true
            return
        }
        let session = generation
        Task { [weak self] in
            guard let self, self.generation == session else { return }
            await self.refresh()
        }
    }

    func refreshShortcuts() async {
        guard accountID != nil, !loadingShortcuts, shortcutExpiry <= Date() else { return }
        let session = generation
        loadingShortcuts = true
        defer { if generation == session { loadingShortcuts = false } }
        do {
            let response = try await apiClient.stickerSearchShortcuts()
            try checkSession(session)
            shortcuts = response.emojis
            shortcutExpiry = Date().addingTimeInterval(TimeInterval(response.maxAgeSeconds))
        } catch {
            guard generation == session, !Task.isCancelled else { return }
            if case APIError.invalidToken = error {
                await onInvalidToken()
            } else {
                shortcutExpiry = Date().addingTimeInterval(60)
            }
        }
    }

    func searchStickers(_ term: String) async throws -> [StickerSearchItem] {
        let session = generation
        do {
            let response = try await apiClient.searchStickers(
                query: term,
                emojis: StickerSearchTerms.keywords(term), limit: 40, offset: 0)
            try checkSession(session)
            return response.stickers
        } catch {
            try checkSession(session)
            if case APIError.invalidToken = error { await onInvalidToken() }
            throw error
        }
    }

    func setPackOrder(_ order: [StickerPackOrderItem]) {
        orderRevision += 1
        packOrder.removeAll(keepingCapacity: true)
        for item in order { packOrder[item.stickerPackId] = item.lastUsedOn }
        sortPacks()
    }

    func createPack(name: String, description: String? = nil) async -> StickerPackSummary? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !pendingMutationIDs.contains("create-sticker-pack"), !Task.isCancelled
        else { return nil }
        let requestGeneration = generation
        pendingMutationIDs.insert("create-sticker-pack")
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.remove("create-sticker-pack") }
        }
        do {
            var created = try await apiClient.createStickerPack(
                name: name, description: trimmedOptional(description))
            try checkSession(requestGeneration)
            created.isSubscribed = true
            ownedPackIDs.insert(created.id)
            subscriptionOverrides.removeValue(forKey: created.id)
            packOrder[created.id] = Self.currentTimestamp()
            replacePack(created)
            if isLoading { refreshChanges.append(.packCreated(created)) }
            return normalized(created)
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t create sticker pack. Please try again."))
            return nil
        }
    }

    func updatePack(
        id: String, name: String?, description: String? = nil,
        visibility: StickerPackVisibility? = nil
    ) async
        -> StickerPackSummary?
    {
        let name = name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard
            !id.isEmpty, isOwnedPack(id),
            name != "",
            !pendingMutationIDs.contains(id),
            !Task.isCancelled
        else { return nil }
        let requestGeneration = generation
        pendingMutationIDs.insert(id)
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.remove(id) }
        }
        do {
            let updated = try await apiClient.updateStickerPack(
                id: id, name: name, description: trimmedOptional(description),
                visibility: visibility)
            try checkSession(requestGeneration)
            guard isOwnedPack(id) else { return nil }
            if let current = serverPacks.first(where: { $0.id == id }),
                current.updatedAt > updated.updatedAt
            {
                return current
            }
            replacePack(updated)
            if isLoading { refreshChanges.append(.packUpdated(updated)) }
            return normalized(updated)
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t update sticker pack. Please try again."))
            return nil
        }
    }

    func deletePack(id: String) async -> Bool {
        guard isOwnedPack(id), !pendingMutationIDs.contains(id), !Task.isCancelled else {
            return false
        }
        let requestGeneration = generation
        pendingMutationIDs.insert(id)
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.remove(id) }
        }
        do {
            try await apiClient.deleteStickerPack(id: id)
            try checkSession(requestGeneration)
            removePack(id)
            if isLoading { refreshChanges.append(.packDeleted(id)) }
            return true
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t delete sticker pack. Please try again."))
            return false
        }
    }

    func addSticker(
        toPack id: String, upload: StickerUpload, emoji: String, name: String? = nil
    ) async -> MessageStickerResponse? {
        let caption = StickerCaption(emoji: emoji, name: name ?? "")
        guard accountID != nil, isOwnedPack(id), caption.canCreate,
            !pendingMutationIDs.contains(id), !Task.isCancelled
        else { return nil }
        let requestGeneration = generation
        pendingMutationIDs.insert(id)
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.remove(id) }
        }
        do {
            let revision = packRevisions[id]
            let sticker = try await apiClient.uploadStickerToPack(
                id: id, upload: upload, emoji: caption.submittedEmoji, name: caption.submittedName)
            try checkSession(requestGeneration)
            guard isOwnedPack(id) else { return nil }
            if revision == packRevisions[id] {
                addSticker(sticker, toCachedPack: id)
                if isLoading { refreshChanges.append(.stickerAdded(packID: id, sticker: sticker)) }
            }
            contentRevision += 1
            return withFavorite(sticker, isFavorite(sticker))
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t add sticker. Please try again."))
            return nil
        }
    }

    func hasUncertainMessageStickerSave(_ message: MessageResponse, packID: String) -> Bool {
        uncertainMessageStickerSaves.contains(messageStickerSaveKey(message, packID: packID))
    }

    /// The server rechecks membership, publication, attachment identity, size and type
    /// before creating media. Never download a stale image and upload it as a new source.
    func addMessageSticker(
        _ message: MessageResponse, toPack id: String, emoji: String, name: String?
    ) async -> MessageStickerResponse? {
        guard message.canAddToStickerPack, accountID != nil, isOwnedPack(id),
            !Task.isCancelled
        else { return nil }
        let key = messageStickerSaveKey(message, packID: id)
        if let saved = messageStickerSaves[key] { return saved }
        guard !uncertainMessageStickerSaves.contains(key) else {
            error = AppLanguage.localized(
                "Couldn’t confirm whether the sticker was added. Check the pack before trying again."
            )
            return nil
        }
        let caption = StickerCaption(emoji: emoji, name: name ?? "")
        guard caption.canCreate, !pendingMutationIDs.contains(id),
            !pendingMutationIDs.contains(key)
        else { return nil }
        let requestGeneration = generation
        pendingMutationIDs.formUnion([id, key])
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.subtract([id, key]) }
        }
        do {
            let revision = packRevisions[id]
            let sticker = try await apiClient.createStickerFromMessage(
                packID: id, chatID: message.chatId, messageID: message.id,
                emoji: caption.submittedEmoji, name: caption.submittedName)
            // A confirmed result still updates the shared library if its sheet closed.
            guard generation == requestGeneration, isOwnedPack(id) else { return nil }
            messageStickerSaves[key] = sticker
            if revision == packRevisions[id] {
                addSticker(sticker, toCachedPack: id)
                if isLoading { refreshChanges.append(.stickerAdded(packID: id, sticker: sticker)) }
            }
            contentRevision += 1
            _ = await loadPack(id, force: true)
            return sticker
        } catch {
            guard generation == requestGeneration else { return nil }
            let definitelyRejected: Bool
            switch error {
            case APIError.invalidToken: definitelyRejected = true
            case APIError.http(let status, _): definitelyRejected = (400..<500).contains(status)
            default: definitelyRejected = false
            }
            if !definitelyRejected {
                uncertainMessageStickerSaves.insert(key)
            }
            let message =
                definitelyRejected
                ? AppLanguage.localized("Couldn’t add sticker. Please try again.")
                : AppLanguage.localized(
                    "Couldn’t confirm whether the sticker was added. Check the pack before trying again."
                )
            await report(error, generation: requestGeneration, message: message)
            return nil
        }
    }

    private func messageStickerSaveKey(_ message: MessageResponse, packID: String) -> String {
        "message-sticker:\(message.chatId):\(message.id):\(message.attachments.first?.id ?? ""):\(packID)"
    }

    func editSticker(packID: String, stickerID: String, caption: StickerCaption) async -> Bool {
        guard isOwnedPack(packID), caption.canEdit, !pendingMutationIDs.contains(packID),
            !Task.isCancelled
        else { return false }
        let session = generation
        pendingMutationIDs.insert(packID)
        error = nil
        defer { if generation == session { pendingMutationIDs.remove(packID) } }
        do {
            let sticker = try await apiClient.updateSticker(
                id: stickerID,
                emoji: caption.submittedEmoji, name: caption.submittedName)
            try checkSession(session)
            guard isOwnedPack(packID), sticker.id == stickerID else { return false }
            applyStickerEdit(sticker, packID: packID)
            if isLoading { refreshChanges.append(.stickerEdited(packID, sticker)) }
            return true
        } catch {
            await report(
                error, generation: session,
                message: AppLanguage.localized("Couldn’t edit sticker. Please try again."))
            return false
        }
    }

    private func applyStickerEdit(_ sticker: MessageStickerResponse, packID: String) {
        let updated = withFavorite(sticker, isFavorite(sticker))
        if let detail = packDetails[packID],
            let index = detail.stickers.firstIndex(where: { $0.id == sticker.id })
        {
            var stickers = detail.stickers
            stickers[index] = updated
            packDetails[packID] = .init(pack: detail.pack, stickers: stickers)
        }
        if let index = favorites.firstIndex(where: { $0.id == sticker.id }) {
            favorites[index] = updated
        }
        for key in messageStickerSaves.keys where messageStickerSaves[key]?.id == sticker.id {
            messageStickerSaves[key] = updated
        }
        contentRevision += 1
    }

    func removeSticker(fromPack id: String, stickerID: String) async -> Bool {
        guard
            !id.isEmpty,
            !stickerID.isEmpty, isOwnedPack(id),
            !pendingMutationIDs.contains(id),
            !Task.isCancelled
        else { return false }
        let requestGeneration = generation
        pendingMutationIDs.insert(id)
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.remove(id) }
        }
        do {
            let revision = packRevisions[id]
            try await apiClient.removeStickerFromPack(id: id, stickerID: stickerID)
            try checkSession(requestGeneration)
            if revision != packRevisions[id] {
                messageStickerSaves = messageStickerSaves.filter { $0.value.id != stickerID }
                return true
            }
            messageStickerSaves = messageStickerSaves.filter { $0.value.id != stickerID }
            removeSticker(stickerID, fromCachedPack: id)
            contentRevision += 1
            if isLoading {
                refreshChanges.append(.stickerRemoved(packID: id, stickerID: stickerID))
            }
            return true
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t remove sticker. Please try again."))
            return false
        }
    }

    func updatePackOrder(_ order: [StickerPackOrderUpdate]) async -> Bool {
        let updates = order.filter { !$0.stickerPackId.isEmpty }
        let ids = Set(updates.map(\.stickerPackId))
        guard !updates.isEmpty, ids.isDisjoint(with: pendingMutationIDs), !Task.isCancelled else {
            return false
        }
        let requestGeneration = generation
        pendingMutationIDs.formUnion(ids)
        error = nil
        defer {
            if generation == requestGeneration { pendingMutationIDs.subtract(ids) }
        }
        do {
            let revision = orderRevision
            try await apiClient.updateStickerPackOrder(updates)
            try checkSession(requestGeneration)
            guard revision == orderRevision else { return true }
            for update in updates { packOrder[update.stickerPackId] = update.lastUsedOn }
            sortPacks()
            return true
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized(
                    "Couldn’t update sticker pack order. Please try again."))
            return false
        }
    }

    func reset() {
        generation += 1
        refreshTask?.cancel()
        refreshTask = nil
        for task in packTasks.values { task.cancel() }

        packTasks.removeAll()
        packLoadIDs.removeAll()

        ownedPackIDs.removeAll()
        serverPacks.removeAll()
        packOrder.removeAll()
        favoriteOverrides.removeAll()
        serverFavoriteIDs.removeAll()
        messageStickerSaves.removeAll()
        uncertainMessageStickerSaves.removeAll()
        subscriptionOverrides.removeAll()
        cancelDiscovery()
        discoveryPacks.removeAll()
        hasLoadedDiscovery = false
        discoveryError = nil
        discoveryCursor = nil
        discoveryRecentWindowDays = 30
        discoveryQuery = ""
        discoverySort = .trending
        displayedDiscoveryQuery = ""
        displayedDiscoverySort = .trending
        discoveryPageRequest = false
        discoverySubscriptionChanges.removeAll()
        discoveryDeletedIDs.removeAll()
        shortcutExpiry = .distantPast
        shortcuts.removeAll()
        loadingShortcuts = false
        packRevisions.removeAll()
        subscriptionRevisions.removeAll()
        discoveryUpdates.removeAll()
        refreshAgain = false
        contentRevision += 1
        refreshChanges.removeAll()
        packs.removeAll()
        favorites.removeAll()
        packDetails.removeAll()
        loadingPackIDs.removeAll()
        pendingMutationIDs.removeAll()
        accountID = nil
        MessageReactionPreferences.setActiveAccount(nil)
        preferences = StickerPreferences()
        pinnedReactions = StickerPreferences.defaultPinnedReactions
        autoSortPacks = false
        autoSortFavorites = false
        hasLoadedLibrary = false
        isLoading = false
        error = nil
    }

    private func loadLibrary(generation requestGeneration: Int) async {
        do {
            try checkSession(requestGeneration)
            async let ownedRequest = apiClient.listOwnedStickerPacks()
            async let subscribedRequest = apiClient.listSubscribedStickerPacks()
            async let favoritesRequest = apiClient.listFavoriteStickers()
            let (owned, subscribed, favoriteStickers) = try await (
                ownedRequest, subscribedRequest, favoritesRequest
            )
            try checkSession(requestGeneration)
            ownedPackIDs = Set(owned.map(\.id))
            var seen = Set<String>()
            let freshPacks = (owned + subscribed).filter { seen.insert($0.id).inserted }
            seen.removeAll(keepingCapacity: true)
            let freshFavorites = favoriteStickers.filter { seen.insert($0.id).inserted }.map {
                withFavorite($0, true)
            }
            serverPacks = freshPacks
            favorites = freshFavorites
            serverFavoriteIDs = freshFavorites.map(\.id)
            favoriteOverrides = Dictionary(
                uniqueKeysWithValues: freshFavorites.map { ($0.id, true) })
            subscriptionOverrides.removeAll()
            hasLoadedLibrary = true
            for change in refreshChanges { apply(change) }
            reconcileDetails()
            sortPacks()
            sortFavorites()
            normalizeCaches()
        } catch {
            await report(
                error, generation: requestGeneration,
                message: AppLanguage.localized("Couldn’t load stickers. Please try again."))
        }
    }

    private func updateFavorite(
        _ sticker: MessageStickerResponse, favorite: Bool, in values: inout [MessageStickerResponse]
    ) {
        if favorite {
            let updated = withFavorite(sticker, true)
            if let index = values.firstIndex(where: { $0.id == sticker.id }) {
                values[index] = updated
            } else {
                values.insert(updated, at: 0)
            }
        } else {
            values.removeAll { $0.id == sticker.id }
        }
    }

    private func updateSubscription(
        _ pack: StickerPackSummary, subscribed: Bool, in values: inout [StickerPackSummary]
    ) {
        if subscribed {
            var updated = pack
            updated.isSubscribed = true
            if let index = values.firstIndex(where: { $0.id == pack.id }) {
                values[index] = updated
            } else {
                values.append(updated)
            }
        } else {
            values.removeAll { $0.id == pack.id }
        }
    }

    private func apply(_ change: Change) {
        switch change {
        case .favorite(let sticker, let favorite):
            favoriteOverrides[sticker.id] = favorite
            updateFavorite(sticker, favorite: favorite, in: &favorites)
            updateFavoriteServerOrder(sticker.id, favorite: favorite)
        case .subscription(let pack, let subscribed):
            guard !ownedPackIDs.contains(pack.id) else { return }
            subscriptionOverrides[pack.id] = subscribed
            updateSubscription(pack, subscribed: subscribed, in: &serverPacks)
        case .membership(let change):
            applyMembership(change)
        case .packChanged(let change):
            applyPackChange(change)
        case .stickerEdited(let id, let sticker):
            applyStickerEdit(sticker, packID: id)
        case .packCreated(let pack):
            ownedPackIDs.insert(pack.id)
            subscriptionOverrides.removeValue(forKey: pack.id)
            replacePack(pack)
        case .packUpdated(let pack):
            replacePack(pack)
        case .packDeleted(let id):
            removePack(id)
        case .stickerAdded(let packID, let sticker):
            addSticker(sticker, toCachedPack: packID)
        case .stickerRemoved(let packID, let stickerID):
            removeSticker(stickerID, fromCachedPack: packID)
        }
    }

    private func replacePack(_ pack: StickerPackSummary) {
        if pack.visibility == .private || pack.deletedAt != nil {
            discoveryDeletedIDs.insert(pack.id)
            discoveryPacks.removeAll { $0.id == pack.id }
        } else if let index = discoveryPacks.firstIndex(where: { $0.id == pack.id }) {
            discoveryPacks[index].pack = pack
        }
        var replacement = pack
        if ownedPackIDs.contains(replacement.id) { replacement.isSubscribed = true }
        if let index = serverPacks.firstIndex(where: { $0.id == replacement.id }) {
            serverPacks[index] = replacement
        } else {
            serverPacks.append(replacement)
        }
        if !replacement.canBrowse(by: accountID) && packDetails[replacement.id] != nil {
            invalidatePack(replacement.id)
        } else if let detail = packDetails[replacement.id] {
            packDetails[replacement.id] = StickerPackDetailResponse(
                pack: normalized(replacement), stickers: detail.stickers)
        }
        sortPacks()
    }

    private func removePack(_ id: String) {
        discoveryDeletedIDs.insert(id)
        discoveryPacks.removeAll { $0.id == id }
        serverPacks.removeAll { $0.id == id }
        ownedPackIDs.remove(id)
        subscriptionOverrides.removeValue(forKey: id)
        packOrder.removeValue(forKey: id)
        invalidatePack(id)
        sortPacks()
    }

    private func addSticker(_ sticker: MessageStickerResponse, toCachedPack id: String) {
        let sticker = withFavorite(sticker, isFavorite(sticker))
        if let detail = packDetails[id] {
            var stickers = detail.stickers
            if let index = stickers.firstIndex(where: { $0.id == sticker.id }) {
                stickers[index] = sticker
            } else {
                stickers.append(sticker)
            }
            packDetails[id] = StickerPackDetailResponse(pack: detail.pack, stickers: stickers)
        }
        updateStickerCount(forPack: id, by: 1)
    }

    private func removeSticker(_ stickerID: String, fromCachedPack id: String) {
        guard let detail = packDetails[id] else {
            updateStickerCount(forPack: id, by: -1)
            return
        }
        let stickers = detail.stickers.filter { $0.id != stickerID }
        guard stickers.count != detail.stickers.count else { return }
        packDetails[id] = StickerPackDetailResponse(pack: detail.pack, stickers: stickers)
        updateStickerCount(forPack: id, by: -1)
    }

    private func updateStickerCount(forPack id: String, by difference: Int) {
        guard let index = serverPacks.firstIndex(where: { $0.id == id }) else { return }
        let current = serverPacks[index]
        let updated = StickerPackSummary(
            id: current.id, ownerUid: current.ownerUid, ownerName: current.ownerName,
            name: current.name, description: current.description, createdAt: current.createdAt,
            updatedAt: current.updatedAt, stickerCount: max(0, current.stickerCount + difference),
            isSubscribed: current.isSubscribed, previewSticker: current.previewSticker,
            visibility: current.visibility, deletedAt: current.deletedAt)
        serverPacks[index] = updated
        if let detail = packDetails[id] {
            packDetails[id] = StickerPackDetailResponse(
                pack: normalized(updated), stickers: detail.stickers)
        }
        sortPacks()
    }

    private func updateFavoriteServerOrder(_ id: String, favorite: Bool) {
        serverFavoriteIDs.removeAll { $0 == id }
        if favorite { serverFavoriteIDs.insert(id, at: 0) }
    }

    private func sortFavorites() {
        if !autoSortFavorites {
            let positions = Dictionary(
                uniqueKeysWithValues: serverFavoriteIDs.enumerated().map {
                    ($0.element, $0.offset)
                })
            favorites.sort {
                (positions[$0.id] ?? Int.max) < (positions[$1.id] ?? Int.max)
            }
            return
        }
        favorites = favorites.enumerated().sorted { lhs, rhs in
            let left = preferences.favoriteOrder[lhs.element.id]
            let right = preferences.favoriteOrder[rhs.element.id]
            if let left, let right, left != right { return left > right }
            if left != nil { return right == nil }
            if right != nil { return false }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func savePreferences() {
        guard let accountID else { return }
        preferences.save(for: accountID)
    }

    private func trimmedOptional(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func currentTimestamp() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    }

    private func sortPacks() {
        packs = serverPacks.enumerated().sorted { lhs, rhs in
            switch (packOrder[lhs.element.id], packOrder[rhs.element.id]) {
            case (let left?, let right?) where left != right: left > right
            case (_?, nil): true
            case (nil, _?): false
            default: lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    private func updateDiscoverySubscription(_ id: String, subscribed: Bool) {
        discoverySubscriptionChanges[id] = subscribed
        if let index = discoveryPacks.firstIndex(where: { $0.id == id }) {
            discoveryPacks[index].pack.isSubscribed = subscribed
        }
    }

    private func normalized(_ pack: StickerPackSummary) -> StickerPackSummary {
        var result = pack
        if let override = subscriptionOverrides[pack.id] {
            result.isSubscribed = override
        } else if let known = serverPacks.first(where: { $0.id == pack.id }) {
            result.isSubscribed = known.isSubscribed
        } else if hasLoadedLibrary {
            result.isSubscribed = false
        }
        return result
    }

    private func normalized(_ detail: StickerPackDetailResponse) -> StickerPackDetailResponse {
        StickerPackDetailResponse(
            pack: normalized(detail.pack),
            stickers: detail.stickers.map { withFavorite($0, isFavorite($0)) })
    }

    private func normalized(_ detail: StickerDetailResponse) -> StickerDetailResponse {
        StickerDetailResponse(
            sticker: withFavorite(detail.sticker, isFavorite(detail.sticker)),
            pack: detail.pack.map(normalized))
    }

    private func withFavorite(_ sticker: MessageStickerResponse, _ favorite: Bool)
        -> MessageStickerResponse
    {
        guard sticker.isFavorited != favorite else { return sticker }
        return MessageStickerResponse(
            id: sticker.id, emoji: sticker.emoji, createdAt: sticker.createdAt,
            isFavorited: favorite,
            media: sticker.media, name: sticker.name
        )
    }

    private func normalizeCaches() {
        packDetails = packDetails.mapValues(normalized)
    }

    private func checkSession(_ requestGeneration: Int) throws {
        try Task.checkCancellation()
        guard generation == requestGeneration else { throw CancellationError() }
    }

    private func report(_ failure: Error, generation requestGeneration: Int, message: String) async
    {
        guard generation == requestGeneration, !(failure is CancellationError), !Task.isCancelled
        else { return }
        error = message
        if case APIError.invalidToken = failure { await onInvalidToken() }
    }
}
