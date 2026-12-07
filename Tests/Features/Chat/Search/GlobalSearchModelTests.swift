import ChahuaAPI
import XCTest

@testable import chahua_apple

@MainActor
final class GlobalSearchModelTests: XCTestCase {
    private func makeModel(history: GlobalSearchHistoryStore.Account? = nil) -> GlobalSearchModel {
        GlobalSearchModel(
            catalog: GlobalSearchSampleData.catalog,
            recentQueries: GlobalSearchSampleData.recentQueries, history: history)
    }

    func testLiveFilterRequestIncludesTheEntireLocalEndDateAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        var filters = GlobalSearchFilters()
        filters.dates.select(day, for: .from, through: day)
        filters.dates.select(day, for: .to, through: day)
        filters.attachment = .link
        let request = GlobalSearchRequest(
            keyword: "", category: .people, sort: .relevance,
            filters: filters, calendar: calendar)
        XCTAssertEqual(request.category, .messages)
        XCTAssertTrue(request.wantsMessages)
        XCTAssertFalse(request.wantsPeople)
        XCTAssertEqual(request.after, day)
        XCTAssertEqual(request.before?.timeIntervalSince(day), 23 * 60 * 60)
        XCTAssertTrue(request.messageQuery().hasLink)
        XCTAssertNil(request.messageQuery().q)
    }

    func testGroupedPreviewsAndCategoryDrillDown() {
        let model = makeModel()
        model.query = "des"
        let categories: [GlobalSearchCategory] = [.chats, .people, .messages]
        XCTAssertEqual(model.results.sections(for: .all), categories.map { .results($0) })
        XCTAssertEqual(categories.map { model.results.count(in: $0) }, [5, 4, 4])
        let (chats, threads) = model.results.visibleChats(for: .all)
        XCTAssertEqual(chats.map(\.id), ["c-design", "c-desmond"])
        XCTAssertEqual(threads.map(\.title), ["Design review notes"])
        XCTAssertEqual(model.results.visiblePeople(for: .all).count, 3)
        XCTAssertEqual(model.results.visibleMessages(for: .all).count, 3)

        model.category = .people
        XCTAssertEqual(model.query, "des")
        XCTAssertEqual(model.results.sections(for: model.category), [.results(.people)])
        XCTAssertEqual(model.results.visiblePeople(for: model.category).count, 4)
        XCTAssertEqual(
            model.results.people.map(\.id), ["p-desiree", "p-desm", "p-desmond", "p-desta"])
        model.category = .all
        XCTAssertEqual(model.results.sections(for: model.category), categories.map { .results($0) })
    }

    func testAllShowsEveryMessageWhenNoOtherCategoryMatches() {
        let snapshot = GlobalSearchSnapshot(messages: GlobalSearchSampleData.catalog.messages)
        XCTAssertEqual(snapshot.visibleMessages(for: .all).map(\.id), snapshot.messages.map(\.id))
    }

    func testThreadOnlyMatchAppearsInChats() {
        let model = makeModel()
        model.query = "desk lamp"
        XCTAssertEqual(model.results.sections(for: .all), [.results(.chats)])
        model.category = .chats
        XCTAssertEqual(model.results.sections(for: model.category), [.results(.chats)])
        let (chats, threads) = model.results.visibleChats(for: model.category)
        XCTAssertTrue(chats.isEmpty)
        XCTAssertEqual(threads.map(\.title), ["Desk lamp recs"])
        XCTAssertEqual(model.results.count(in: model.category), 1)
        XCTAssertEqual(model.query, "desk lamp")
    }

    func testSearchDateRangeAllowsOpenEndsAndNormalizesCrossedBounds() {
        let days = GlobalSearchSampleData.catalog.messages.map(\.date).sorted()
        let (first, middle, last, future) = (days[0], days[1], days[2], days[3])
        var range = GlobalSearchDateRange()

        range.select(last, for: .to, through: last)
        XCTAssertNil(range.from)
        XCTAssertEqual(range.to, last)
        XCTAssertFalse(range.containsInClosedRange(middle))
        range.select(first, for: .from, through: last)
        XCTAssertTrue(range.containsInClosedRange(middle))
        XCTAssertTrue(range.containsInClosedRange(last))
        XCTAssertFalse(range.containsInClosedRange(future))

        // Future dates are rejected without disturbing the existing range.
        range.select(future, for: .to, through: last)
        XCTAssertEqual(range.from, first)
        XCTAssertEqual(range.to, last)

        // Picking from > to replaces from and clears the crossed to bound.
        range.select(middle, for: .to, through: last)
        XCTAssertEqual(range.to, middle)
        range.select(last, for: .from, through: last)
        XCTAssertEqual(range.from, last)
        XCTAssertNil(range.to)

        // Picking to < from replaces to and clears the crossed from bound.
        range.select(first, for: .to, through: last)
        XCTAssertNil(range.from)
        XCTAssertEqual(range.to, first)

        // Single-day range (from == to) and clearing bounds.
        range.select(first, for: .from, through: last)
        XCTAssertEqual(range.from, first)
        XCTAssertEqual(range.to, first)
        XCTAssertTrue(range.containsInClosedRange(first))
        range.clear(.to)
        XCTAssertEqual(range.from, first)
        XCTAssertNil(range.to)
        range.clear(.from)
        XCTAssertTrue(range.isEmpty)
    }

    func testSenderDraftKeepsKeywordsAroundUnicodeCaret() throws {
        let original = "🔎 build"
        let (text, offset) = GlobalSearchFilterDraft.inserting(
            .sender, in: original, selection: NSRange(location: "🔎".utf16.count, length: 0))
        XCTAssertEqual(text, "🔎 from:@ build")
        let draft = try XCTUnwrap(
            GlobalSearchFilterDraft(
                query: "🔎 from:@mi build", selection: NSRange(location: offset + 2, length: 0)))
        XCTAssertEqual(draft.name, "mi")
        XCTAssertEqual(draft.committing(in: "🔎 from:@mi build").0, original)
        XCTAssertNil(GlobalSearchFilterDraft(query: "🔎 from:@mi build", selection: nil))
    }

    func testSenderSuggestionsMatchNamesAndHandles() {
        let model = makeModel()
        XCTAssertEqual(model.suggestions(for: .sender, matching: "").first?.id, "p-mika")
        XCTAssertEqual(model.suggestions(for: .sender, matching: "MI").map(\.id), ["p-mika"])
        XCTAssertEqual(model.suggestions(for: .sender, matching: "Park").map(\.id), ["p-desiree"])
        XCTAssertTrue(model.suggestions(for: .sender, matching: "no-such-sender").isEmpty)
    }

    func testConversationSuggestionsIncludeChatsAndThreadsAndReplaceOnlyInToken() throws {
        let model = makeModel()
        let suggestions = model.suggestions(for: .conversation, matching: "DES")
        XCTAssertEqual(
            suggestions.map(\.id), ["c-design", "c-desmond", "c-desk", "t-design", "t-desk"])
        XCTAssertTrue(model.suggestions(for: .conversation, matching: "park").isEmpty)

        let sender = try XCTUnwrap(model.suggestions(for: .sender, matching: "mi").first)
        var filters = GlobalSearchFilters()
        filters.setSuggestion(sender)
        filters.setSuggestion(suggestions[0])
        filters.setSuggestion(suggestions[3])
        XCTAssertEqual(filters.tokens.map(\.kind), [.sender, .conversation])
        guard case .suggestion(.thread(let thread)) = filters.tokens.last else {
            return XCTFail("A thread replaces the chat in the In token")
        }
        XCTAssertEqual(thread.id, "t-design")
    }

    func testConversationDraftUsesThePrefixAtTheCaretAndKeepsOtherKeywords() throws {
        let source = "from:@mi IN:#des build"
        let offset = "from:@mi IN:#de".utf16.count
        let draft = try XCTUnwrap(
            GlobalSearchFilterDraft(query: source, selection: NSRange(location: offset, length: 0)))
        XCTAssertEqual(draft.kind, .conversation)
        XCTAssertEqual(draft.name, "de")
        XCTAssertEqual(draft.committing(in: source).0, "from:@mi build")
        XCTAssertNil(GlobalSearchFilterDraft(query: "joinin:#des", selection: nil))
    }

    func testFilterTokensKeepOrderAndReplaceOrRemoveTheMatchingFilter() {
        var filters = GlobalSearchFilters()
        let day = Date(timeIntervalSince1970: 0)
        filters.dates.select(day, for: .from, through: day)
        filters.attachment = .link
        filters.dates.select(day, for: .to, through: day)
        filters.attachment = .attachment
        XCTAssertEqual(filters.tokens.map(\.kind), [.date, .attachment])
        XCTAssertEqual(filters.dates.from, day)
        XCTAssertEqual(filters.dates.to, day)
        XCTAssertEqual(filters.attachment, .attachment)

        filters.dates.clear(.from)
        XCTAssertEqual(filters.tokens.map(\.kind), [.date, .attachment])
        filters.dates.clear(.to)
        XCTAssertEqual(filters.tokens.map(\.kind), [.attachment])

        filters.dates.select(day, for: .to, through: day)
        filters.remove(.attachment)
        XCTAssertNil(filters.attachment)
        XCTAssertEqual(filters.tokens.map(\.kind), [.date])
        XCTAssertEqual(filters.dates.to, day)
    }

    func testMessageSortPersistsAcrossCategoriesAndQueries() {
        let model = makeModel()
        model.query = "des"
        let relevance = ["m-design", "m-desktop", "m-describe", "m-desk"]
        let newest = ["m-desk", "m-design", "m-desktop", "m-describe"]
        XCTAssertEqual(model.results.messages.map(\.id), relevance)
        model.sort = .newest
        XCTAssertEqual(model.results.messages.map(\.id), newest)
        model.category = .people
        model.query = "DES"
        model.category = .messages
        XCTAssertEqual(model.sort, .newest)
        XCTAssertEqual(model.results.messages.map(\.id), newest)
        model.sort = .relevance
        XCTAssertEqual(model.results.messages.map(\.id), relevance)
    }

    func testEqualMessageDatesUseStableIdentifiers() {
        let messages = GlobalSearchSampleData.catalog.messages
        let date = messages[0].date
        let tied = messages.prefix(2).reversed().map {
            GlobalSearchMessage(
                id: $0.id, sender: $0.sender, chat: $0.chat, text: $0.text, date: date)
        }
        XCTAssertEqual(GlobalSearchSort.newest.ordered(tied).map(\.id), ["m-design", "m-desktop"])
    }

    func testInviteCodeMatchesOnlyOrdinarySearchResults() {
        let model = makeModel()
        model.query = "7KQ2PX"
        XCTAssertEqual(model.results.sections(for: .all), [.results(.messages)])
        XCTAssertEqual(model.results.messages.map(\.id), ["m-invite"])
        model.query = "https://example.invalid/chats/join/7KQ2PX"
        XCTAssertTrue(model.results.sections(for: .all).isEmpty)
    }

    func testSingleCharacterKeywordIsSentToMessageSearch() {
        let request = GlobalSearchRequest(
            keyword: "猫", category: .messages, sort: .relevance,
            filters: GlobalSearchFilters(), calendar: .current)
        XCTAssertTrue(request.wantsMessages)
        XCTAssertEqual(request.messageQuery().q, "猫")
    }

    func testTrimmedQueriesAndUnicodeMatching() {
        let model = makeModel()
        model.query = " \n\t "
        XCTAssertTrue(model.trimmedQuery.isEmpty)
        XCTAssertTrue(model.results.sections(for: .all).isEmpty)
        model.query = " DES "
        XCTAssertEqual(model.results.chats.map(\.id), ["c-design", "c-desmond", "c-desk"])
        model.query = "desiree"
        XCTAssertEqual(model.results.people.map(\.name), ["Desirée Park"])
        model.query = "desm"
        XCTAssertEqual(model.results.people.map(\.id), ["p-desm", "p-desmond"])
        model.query = "周末"
        XCTAssertEqual(model.results.chats.map(\.name), ["周末徒步队"])
        XCTAssertEqual(model.results.messages.map(\.text), ["周末一起去徒步吗？🥾"])
        model.query = "🥾"
        XCTAssertEqual(model.results.messages.map(\.id), ["m-hike"])
        model.query = "d"
        XCTAssertFalse(model.results.threads.isEmpty)
    }

    func testRecentsRecordExplicitUseAndKeepTheLatestTwenty() {
        let model = makeModel()
        let seeds = model.recentQueries
        model.query = " des "
        XCTAssertEqual(model.recentQueries, seeds)
        model.submitQuery()
        model.query = "DES"
        model.submitQuery()
        XCTAssertEqual(model.recentQueries, ["DES"] + seeds)
        model.query = "Dés"
        model.submitQuery()
        XCTAssertEqual(model.recentQueries, ["Dés"] + seeds)
        model.category = .messages
        model.sort = .newest
        model.useRecent("mika")
        XCTAssertEqual(model.query, "mika")
        XCTAssertEqual(model.category, .all)
        XCTAssertEqual(model.sort, .newest)
        XCTAssertEqual(model.recentQueries.prefix(2), ["mika", "Dés"])
        model.removeRecent("des")
        XCTAssertFalse(model.recentQueries.contains("Dés"))
        model.clearQuery()
        model.submitQuery()
        XCTAssertEqual(model.recentQueries.first, "mika")

        for index in 1...22 {
            model.query = "note \(index)"
            model.submitQuery()
        }
        let capped = (3...22).reversed().map { "note \($0)" }
        XCTAssertEqual(model.recentQueries, capped)
        model.beginPresentation()
        XCTAssertEqual(model.recentQueries, capped)
        model.clearRecents()
        model.query = "des"
        model.category = .people
        model.sort = .newest
        model.beginPresentation()
        XCTAssertTrue(model.query.isEmpty)
        XCTAssertTrue(model.results.sections(for: .all).isEmpty)
        XCTAssertEqual(model.category, .all)
        XCTAssertEqual(model.sort, .relevance)
        XCTAssertTrue(model.recentQueries.isEmpty)
        XCTAssertEqual(makeModel().recentQueries, GlobalSearchSampleData.recentQueries)
    }

    func testRecentSearchesRestoreAndClearOnlyForTheSameAccountAndServer() throws {
        let suite = "GlobalSearchHistoryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = GlobalSearchHistoryStore(defaults: defaults, namespace: "https://one.example")
        let otherServer = GlobalSearchHistoryStore(
            defaults: defaults, namespace: "https://two.example")
        let model = makeModel(history: history.account(1))
        let secondWindow = makeModel(history: history.account(1))
        makeModel(history: history.account(2)).useRecent("Other account")
        makeModel(history: otherServer.account(1)).useRecent("Other server")

        for index in 1...23 {
            model.query = "note \(index)"
            model.submitQuery()
        }
        model.query = "not submitted"
        let expected = (4...23).reversed().map { "note \($0)" }

        func reopen() throws -> GlobalSearchModel {
            let reloaded = GlobalSearchHistoryStore(
                defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                namespace: "https://one.example")
            return makeModel(history: reloaded.account(1))
        }

        XCTAssertEqual(try reopen().recentQueries, expected)
        XCTAssertEqual(secondWindow.recentQueries, expected)
        secondWindow.removeRecent("NOTE 23")
        XCTAssertEqual(model.recentQueries, Array(expected.dropFirst()))
        XCTAssertEqual(try reopen().recentQueries, Array(expected.dropFirst()))

        secondWindow.clearRecents()
        XCTAssertTrue(try reopen().recentQueries.isEmpty)
        XCTAssertTrue(model.recentQueries.isEmpty)
        XCTAssertEqual(makeModel(history: history.account(2)).recentQueries, ["Other account"])
        XCTAssertEqual(makeModel(history: otherServer.account(1)).recentQueries, ["Other server"])
    }
}
