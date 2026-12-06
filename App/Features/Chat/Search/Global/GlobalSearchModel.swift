import Combine
import Foundation

@MainActor
final class GlobalSearchModel: ObservableObject {
    @Published var query = "" {
        didSet {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != trimmedQuery else { return }
            trimmedQuery = trimmed
            var snapshot = catalog.matching(trimmed)
            relevanceMessages = snapshot.messages
            snapshot.messages = sort.ordered(relevanceMessages)
            results = snapshot
        }
    }
    @Published var category: GlobalSearchCategory = .all
    @Published var sort: GlobalSearchSort = .relevance {
        didSet {
            guard sort != oldValue else { return }
            results.messages = sort.ordered(relevanceMessages)
        }
    }
    @Published private(set) var results = GlobalSearchSnapshot()
    @Published private(set) var recentQueries: [String]
    private(set) var trimmedQuery = ""

    private let catalog: GlobalSearchCatalog
    private var relevanceMessages: [GlobalSearchMessage] = []

    init(
        catalog: GlobalSearchCatalog = GlobalSearchSampleData.catalog,
        recentQueries: [String] = GlobalSearchSampleData.recentQueries
    ) {
        self.catalog = catalog
        self.recentQueries = recentQueries
    }

    func beginPresentation() {
        clearQuery()
        category = .all
        sort = .relevance
    }

    func clearQuery() {
        query = ""
    }

    func submitQuery() {
        guard !trimmedQuery.isEmpty else { return }
        var history = recentQueries.filter { !Self.sameQuery($0, trimmedQuery) }
        history.insert(trimmedQuery, at: 0)
        if history.count > 10 { history.removeLast(history.count - 10) }
        recentQueries = history
    }

    func useRecent(_ query: String) {
        self.query = query
        category = .all
        submitQuery()
    }

    func removeRecent(_ query: String) {
        recentQueries.removeAll { Self.sameQuery($0, query) }
    }

    func clearRecents() {
        recentQueries.removeAll()
    }

    private static func sameQuery(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: GlobalSearchMatch.options) == .orderedSame
    }
}
