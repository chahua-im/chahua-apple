import ChahuaAPI
import Combine
import Foundation

@MainActor
final class GlobalSearchModel: ObservableObject {
    @Published var query = "" {
        didSet {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != trimmedQuery else { return }
            trimmedQuery = trimmed
            if let catalog {
                let snapshot = catalog.matching(trimmed)
                relevanceMessages = snapshot.messages
                results = snapshot
                results.messages = sort.ordered(relevanceMessages)
            }
        }
    }
    @Published var category: GlobalSearchCategory = .all
    @Published var sort: GlobalSearchSort = .relevance {
        didSet {
            if catalog != nil, sort != oldValue {
                results.messages = sort.ordered(relevanceMessages)
            }
        }
    }
    @Published private(set) var results = GlobalSearchSnapshot()
    @Published private(set) var recentQueries: [String]
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    @Published private(set) var nextOffset: Int?
    @Published private(set) var isLoadingMore = false
    @Published private(set) var pageFailed = false
    @Published private(set) var suggestionsFailed = false
    @Published private(set) var suggestionsLoading = false
    @Published private var senderResults: [GlobalSearchSuggestion] = []
    @Published private var chatSuggestions: [GlobalSearchSuggestion] = []
    private var chatSuggestionTerm: String?
    private var senderTerm: String?
    private(set) var loadedRequest: GlobalSearchRequest?
    private(set) var trimmedQuery = ""

    private let store: ChatStore?
    private let catalog: GlobalSearchCatalog?
    private let history: GlobalSearchHistoryStore.Account?
    private var historyUpdates: AnyCancellable?
    private var relevanceMessages: [GlobalSearchMessage] = []

    init(store: ChatStore, history: GlobalSearchHistoryStore.Account) {
        self.store = store
        catalog = nil
        self.history = history
        recentQueries = history.queries
        observeHistory()
    }

    init(
        catalog: GlobalSearchCatalog, recentQueries: [String],
        history: GlobalSearchHistoryStore.Account? = nil
    ) {
        store = nil
        self.catalog = catalog
        self.history = history
        self.recentQueries = history?.queries ?? recentQueries
        observeHistory()
    }

    private func observeHistory() {
        historyUpdates = history?.updates.sink { [weak self] queries in
            self?.recentQueries = queries
        }
    }

    func beginPresentation() {
        clearQuery()
        category = .all
        sort = .relevance
        chatSuggestionTerm = nil
        chatSuggestions = []
        loadedRequest = nil
        results = GlobalSearchSnapshot()
        nextOffset = nil
        senderTerm = nil
        senderResults = []
    }

    func load(_ request: GlobalSearchRequest) async {
        guard let store else { return }
        loadedRequest = request
        results = GlobalSearchSnapshot()
        failed = false
        nextOffset = nil
        isLoadingMore = false
        pageFailed = false
        isLoading = !request.isEmpty
        guard !request.isEmpty else { return }
        defer { if !Task.isCancelled, loadedRequest == request { isLoading = false } }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }

        async let conversations = loadChats(
            if: request.wantsDirectory, name: request.keyword, store: store)
        async let people = loadPeople(if: request.wantsPeople, name: request.keyword, store: store)
        async let messages = loadMessages(if: request.wantsMessages, request: request, store: store)
        let (local, foundPeople, page) = await (conversations, people, messages)
        guard !Task.isCancelled, loadedRequest == request else { return }

        var snapshot = GlobalSearchSnapshot()
        if case .success(let chats) = local { snapshot.chats = chats }
        if case .success(let members) = foundPeople { snapshot.people = members }
        if case .success(let page?) = page {
            snapshot.messages = projectMessages(page.messages, store: store)
            nextOffset = page.nextOffset
        }
        failed = local.isFailure || foundPeople.isFailure || page.isFailure
        results = snapshot
    }

    func loadMore(_ request: GlobalSearchRequest) async {
        guard let store, loadedRequest == request, let nextOffset, !isLoadingMore else { return }
        isLoadingMore = true
        pageFailed = false
        defer {
            if loadedRequest == request, self.nextOffset == nextOffset || !Task.isCancelled {
                isLoadingMore = false
            }
        }
        do {
            let page = try await store.searchFilteredMessages(
                query: request.messageQuery(offset: nextOffset))
            guard !Task.isCancelled, loadedRequest == request else { return }
            let ids = Set(results.messages.map(\.id))
            results.messages.append(
                contentsOf: projectMessages(page.messages, store: store).filter {
                    !ids.contains($0.id)
                })
            self.nextOffset = page.nextOffset
        } catch {
            if !Task.isCancelled, loadedRequest == request { pageFailed = true }
        }
    }

    func loadSuggestions(for kind: GlobalSearchFilterDraft.Kind, name: String) async {
        guard let store else { return }
        suggestionsFailed = false
        suggestionsLoading = true
        defer { if !Task.isCancelled { suggestionsLoading = false } }
        if kind == .conversation {
            chatSuggestionTerm = nil
            chatSuggestions = []
            if !name.isEmpty {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            switch await loadChats(if: true, name: name, store: store) {
            case .success(let chats):
                guard !Task.isCancelled else { return }
                chatSuggestionTerm = name
                chatSuggestions = chats.map(GlobalSearchSuggestion.chat)
            case .failure:
                if !Task.isCancelled { suggestionsFailed = true }
            }
        } else if !name.isEmpty {
            senderTerm = nil
            senderResults = []
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            switch await loadPeople(if: true, name: name, store: store) {
            case .success(let people):
                guard !Task.isCancelled else { return }
                senderTerm = name
                senderResults = people.map(GlobalSearchSuggestion.person)
            case .failure:
                if !Task.isCancelled { suggestionsFailed = true }
            }
        }
    }

    func suggestions(for kind: GlobalSearchFilterDraft.Kind, matching name: String)
        -> [GlobalSearchSuggestion]
    {
        switch kind {
        case .conversation:
            if catalog != nil { return conversationSuggestions(matching: name) }
            return name == chatSuggestionTerm ? chatSuggestions : []
        case .sender:
            if let catalog {
                return fixtureSenders(catalog, matching: name).map(GlobalSearchSuggestion.person)
            }
            if !name.isEmpty { return name == senderTerm ? senderResults : [] }
            var seen = Set<Int32>()
            return [store?.state.chats ?? [], store?.state.archivedChats ?? []].flatMap { rows in
                rows.compactMap { chat in
                    guard let peer = chat.peer, seen.insert(peer.uid).inserted else { return nil }
                    return .person(GlobalSearchPerson(member: peer))
                }
            }
        }
    }

    private func conversationSuggestions(matching name: String) -> [GlobalSearchSuggestion] {
        func matches(_ text: String) -> Bool {
            name.isEmpty || GlobalSearchMatch.range(in: text, for: name) != nil
        }
        var suggestions: [GlobalSearchSuggestion] = []
        for chat in catalog?.chats ?? [] where matches(chat.name) {
            suggestions.append(.chat(chat))
        }
        for thread in catalog?.threads ?? [] where matches(thread.title) {
            suggestions.append(.thread(thread))
        }
        return suggestions
    }

    private func fixtureSenders(_ catalog: GlobalSearchCatalog, matching name: String)
        -> [GlobalSearchPerson]
    {
        if !name.isEmpty {
            return catalog.people.filter {
                GlobalSearchMatch.range(in: $0.handle, for: name) != nil
                    || GlobalSearchMatch.range(in: $0.name, for: name) != nil
            }
        }
        let messagesBySender = Dictionary(grouping: catalog.messages, by: \.sender)
        return catalog.people.sorted {
            let lhs = messagesBySender[$0.name] ?? []
            let rhs = messagesBySender[$1.name] ?? []
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return (lhs.max { $0.date < $1.date }?.date ?? .distantPast)
                > (rhs.max { $0.date < $1.date }?.date ?? .distantPast)
        }
    }

    private func loadChats(if needed: Bool, name: String, store: ChatStore) async -> Result<
        [GlobalSearchChat], Error
    > {
        guard needed, name.unicodeScalars.count <= 100 else { return .success([]) }
        do {
            let response = try await store.searchChats(query: name.isEmpty ? nil : name)
            return .success(
                response.items.map { item in
                    let cached = store.chat(id: item.chatId)
                    return GlobalSearchChat(
                        id: item.chatId,
                        name: item.name ?? cached?.chatDisplayName ?? AppLanguage.localized("Chat"),
                        kind: item.kind == .dm ? .directMessage : .group(memberCount: nil),
                        avatarURL: item.kind == .dm ? cached?.peer?.avatarUrl : cached?.avatar)
                })
        } catch { return .failure(error) }
    }

    private func loadPeople(if needed: Bool, name: String, store: ChatStore) async -> Result<
        [GlobalSearchPerson], Error
    > {
        guard needed else { return .success([]) }
        do {
            let response = try await store.searchUsers(query: name)
            return .success(response.members.map(GlobalSearchPerson.init(member:)))
        } catch { return .failure(error) }
    }

    private func loadMessages(if needed: Bool, request: GlobalSearchRequest, store: ChatStore) async
        -> Result<SearchMessagesResponse?, Error>
    {
        guard needed else { return .success(nil) }
        do {
            return .success(try await store.searchFilteredMessages(query: request.messageQuery()))
        } catch { return .failure(error) }
    }

    private func projectMessages(_ messages: [MessageResponse], store: ChatStore)
        -> [GlobalSearchMessage]
    {
        messages.map { message in
            let name = store.chat(id: message.chatId)?.chatDisplayName
            return GlobalSearchMessage(source: message, chatName: name)
        }
    }

    func clearQuery() { query = "" }

    func submitQuery() {
        guard !trimmedQuery.isEmpty else { return }
        var history = recentQueries.filter { !Self.sameQuery($0, trimmedQuery) }
        history.insert(trimmedQuery, at: 0)
        let limit = GlobalSearchHistoryStore.limit
        if history.count > limit { history.removeLast(history.count - limit) }
        replaceRecents(with: history)
    }

    func useRecent(_ query: String) {
        self.query = query
        category = .all
        submitQuery()
    }

    func removeRecent(_ query: String) {
        replaceRecents(with: recentQueries.filter { !Self.sameQuery($0, query) })
    }

    func clearRecents() { replaceRecents(with: []) }

    private func replaceRecents(with queries: [String]) {
        guard queries != recentQueries else { return }
        if let history {
            history.replace(with: queries)
        } else {
            recentQueries = queries
        }
    }

    private static func sameQuery(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: GlobalSearchMatch.options) == .orderedSame
    }
}

extension Result {
    fileprivate var isFailure: Bool { if case .failure = self { true } else { false } }
}
