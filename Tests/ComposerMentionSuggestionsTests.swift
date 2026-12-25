import ChahuaAPI
import Combine
import XCTest

@testable import chahua_apple

@MainActor
final class ComposerMentionSuggestionsTests: XCTestCase {
    func testEveryoneIsImmediateButNeedsDeliberateSelectionEvenWithoutMatchingMembers() {
        let model = ComposerMentionSuggestionsModel()
        let input = ComposerInputState()
        let localized = String(MessageMentions.everyoneName.prefix(1))
        for term in ["", localized, "ALL"] {
            let query = ComposerMentionQuery(
                query: term, range: NSRange(location: 0, length: term.utf16.count + 1))
            model.update(query, search: nil, canMentionEveryone: true)
            XCTAssertTrue(model.offersEveryone)
            XCTAssertNil(model.selectedTarget)
            XCTAssertTrue(model.handle(.accept, input: input))
            XCTAssertNil(model.selectedTarget)
            XCTAssertTrue(model.handle(.down, input: input))
            XCTAssertEqual(model.selectedTarget, .everyone)
            model.update(query, search: nil, canMentionEveryone: false)
            XCTAssertNil(model.selectedTarget)
            XCTAssertFalse(model.handle(.accept, input: input))
        }
        let unrelated = ComposerMentionQuery(query: "ada", range: NSRange(location: 0, length: 4))
        model.update(unrelated, search: nil, canMentionEveryone: true)
        XCTAssertFalse(model.offersEveryone)
    }

    func testEveryoneDoesNotDisplaceDefaultMemberAndArrowNavigationIsDeliberate() async {
        let input = ComposerInputState()
        let model = ComposerMentionSuggestionsModel()
        let results = expectation(description: "members loaded")
        let observation = model.$members.filter { !$0.isEmpty }.first().sink { _ in
            results.fulfill()
        }
        defer { observation.cancel() }
        let query = ComposerMentionQuery(query: "", range: NSRange(location: 0, length: 1))
        let search: ComposerMemberSearch = { _ in [.init(uid: 42, username: "Ada")]
        }
        model.update(query, search: search)
        await fulfillment(of: [results], timeout: 2)
        XCTAssertEqual(model.selectedTarget, .member(42))
        model.update(query, search: search, canMentionEveryone: true)
        XCTAssertEqual(model.selectedTarget, .member(42))
        XCTAssertTrue(model.handle(.up, input: input))
        XCTAssertEqual(model.selectedTarget, .everyone)
        XCTAssertTrue(model.handle(.down, input: input))
        XCTAssertEqual(model.selectedTarget, .member(42))
    }

    func testLateSearchCannotReplaceNewQueryOrReopenDismissedPicker() async throws {
        let model = ComposerMentionSuggestionsModel()
        let firstStarted = expectation(description: "first search")
        let secondStarted = expectation(description: "second search")
        var first: CheckedContinuation<[MemberResponse], Error>?
        let firstFinished = expectation(description: "first response")
        let secondFinished = expectation(description: "second response")
        var second: CheckedContinuation<[MemberResponse], Error>?
        let search: ComposerMemberSearch = { query in
            defer {
                if query.q == "a" { firstFinished.fulfill() } else { secondFinished.fulfill() }
            }
            return try await withCheckedThrowingContinuation { continuation in
                if query.q == "a" {
                    first = continuation
                    firstStarted.fulfill()
                } else {
                    second = continuation
                    secondStarted.fulfill()
                }
            }
        }
        model.update(
            .init(query: "a", range: NSRange(location: 0, length: 2)), search: search)
        await fulfillment(of: [firstStarted], timeout: 2)
        model.update(
            .init(query: "b", range: NSRange(location: 0, length: 2)), search: search)
        await fulfillment(of: [secondStarted], timeout: 2)
        let obsolete = try XCTUnwrap(first)
        let current = try XCTUnwrap(second)
        obsolete.resume(returning: [.init(uid: 1, username: "Ada")])
        await fulfillment(of: [firstFinished], timeout: 2)
        XCTAssertEqual(model.query?.query, "b")
        XCTAssertTrue(model.members.isEmpty)
        model.dismiss()
        current.resume(returning: [.init(uid: 2, username: "Bob")])
        await fulfillment(of: [secondFinished], timeout: 2)
        XCTAssertNil(model.query)
        XCTAssertTrue(model.members.isEmpty)
        XCTAssertFalse(model.isLoading)
    }

    func testRecentSpeakersStayOrderedUntilReopenedAndDropRecalledSpeakers() throws {
        let model = ComposerMentionSuggestionsModel()
        let query = ComposerMentionQuery(query: "", range: NSRange(location: 0, length: 1))
        let search: ComposerMemberSearch = { _ in
            XCTFail("A full list of speakers does not need a lookup")
            return []
        }
        var messages = try (1...10).map {
            try TimelineTestFixtures.message(id: UInt64($0), senderID: Int32($0), at: $0)
        }
        messages.append(
            try TimelineTestFixtures.message(id: 11, senderID: 3, senderName: "Latest", at: 11))
        model.update(
            query, search: search, history: .init(messages), accountID: 10, replySenderID: 9)
        XCTAssertEqual(model.members.map(\.uid), [3, 8, 7, 6, 5, 4, 2, 1])
        XCTAssertEqual(model.members.first?.username, "Latest")
        XCTAssertFalse(model.isLoading)
        messages.append(try TimelineTestFixtures.message(id: 12, senderID: 1, at: 12))
        model.update(
            query, search: search, history: .init(messages), accountID: 10, replySenderID: 9)
        XCTAssertEqual(model.members.map(\.uid), [3, 8, 7, 6, 5, 4, 2, 1])
        model.update(nil, search: search, accountID: 10)
        model.update(
            query, search: search, history: .init(messages), accountID: 10, replySenderID: 9)
        XCTAssertEqual(model.members.first?.uid, 1)
        model.update(
            query, search: search, history: .init(messages, deletedIDs: [MessageID(8)]),
            accountID: 10, replySenderID: 9)
        XCTAssertEqual(model.members.map(\.uid), [1, 3, 7, 6, 5, 4, 2])
    }

    func testDeparturesFilterLateAndCachedKeywordResultsUntilRejoin() async throws {
        let model = ComposerMentionSuggestionsModel()
        let query = ComposerMentionQuery(query: "AL", range: NSRange(location: 0, length: 3))
        let speaker = try TimelineTestFixtures.message(
            id: 1, senderID: 2, senderName: "Alice", at: 1)
        let removal = try TimelineTestFixtures.message(
            id: 2, senderID: 1, at: 2, type: .system,
            fields: ["systemKind": "member_removed", "systemLinks": ["uid": 2]])
        let joined = try TimelineTestFixtures.message(
            id: 3, senderID: 2, at: 3, type: .system,
            fields: ["systemKind": "member_joined"])
        let completed = expectation(description: "keyword response applied")
        let observation = model.$isLoading.drop(while: { !$0 }).filter { !$0 }.first().sink { _ in
            completed.fulfill()
        }
        defer { observation.cancel() }
        var requests = 0
        let search: ComposerMemberSearch = { _ in
            requests += 1
            return [
                .init(uid: 1), .init(uid: 2, username: "Alice"), .init(uid: 3, username: "Alan"),
            ]
        }
        model.update(
            query, search: search, history: .init([speaker]), accountID: 1, replySenderID: 2)
        XCTAssertEqual(model.members.map(\.uid), [2], "A name search includes the reply author")
        model.update(query, search: search, history: .init([speaker, removal]), accountID: 1)
        XCTAssertTrue(model.members.isEmpty)
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(model.members.map(\.uid), [3])
        model.update(nil, search: search, accountID: 1)
        model.update(query, search: search, history: .init([speaker, removal]), accountID: 1)
        XCTAssertEqual(model.members.map(\.uid), [3])
        model.update(
            query, search: search, history: .init([speaker, removal, joined]), accountID: 1)
        XCTAssertEqual(model.members.map(\.uid), [2, 3])
        XCTAssertEqual(requests, 1)
    }

    func testKeywordLookupIsAuthoritativeAndDefaultLookupFillsRecentGaps() throws {
        let older = try TimelineTestFixtures.message(id: 1, senderID: 10, at: 1)
        let speaker = try TimelineTestFixtures.message(id: 2, senderID: 2, at: 2)
        let left = try TimelineTestFixtures.message(
            id: 3, senderID: 4, at: 3, type: .system,
            fields: ["systemKind": "member_left"])
        let deleted = try TimelineTestFixtures.message(id: 4, senderID: 5, at: 4, isDeleted: true)
        let history = ComposerMentionHistory(
            [older] + Array(repeating: speaker, count: 98) + [left, deleted])
        let recent = history.matching("", excluding: 1)
        XCTAssertEqual(recent.map(\.uid), [2])
        let remote = [
            MemberResponse(uid: 3), .init(uid: 4), .init(uid: 2, username: "New name"),
            .init(uid: 3),
        ]
        let matches = history.candidates(
            recent: recent, remote: remote, hasKeyword: false,
            accountID: 1, replySenderID: nil)
        XCTAssertEqual(matches.map(\.uid), [2, 3])
        XCTAssertEqual(matches.first?.username, "New name")
        XCTAssertEqual(
            history.candidates(
                recent: recent, remote: remote, hasKeyword: false,
                accountID: 1, replySenderID: 2
            ).map(\.uid), [3])
        XCTAssertEqual(
            history.candidates(
                recent: recent, remote: [.init(uid: 3)], hasKeyword: true,
                accountID: 1, replySenderID: 3
            ).map(\.uid), [3])
    }

    func testChangingPreeditKeepsOldRowsVisibleButNotSelectable() throws {
        let model = ComposerMentionSuggestionsModel()
        let input = ComposerInputState()
        let member = try TimelineTestFixtures.message(id: 1, senderID: 2, at: 1)
        let history = ComposerMentionHistory([member])
        model.update(
            .init(query: "a", range: .init(location: 0, length: 2)),
            search: nil, history: history)
        XCTAssertEqual(model.selectedTarget, .member(2))
        model.update(
            .init(query: "ab", range: .init(location: 0, length: 3)),
            search: { _ in [] }, history: history)
        XCTAssertEqual(model.displayedMembers.map(\.uid), [2])
        XCTAssertNil(model.selectedTarget)
        XCTAssertFalse(model.handle(.down, input: input))
        XCTAssertTrue(model.handle(.accept, input: input))
        model.dismiss()
        XCTAssertTrue(model.displayedMembers.isEmpty)
    }

    func testEscapeStaysDismissedUntilTheCaretQueryChanges() {
        let input = ComposerInputState()
        let model = ComposerMentionSuggestionsModel()
        let search: ComposerMemberSearch = { _ in [] }
        let initial = ComposerMentionQuery(query: "", range: NSRange(location: 0, length: 1))
        model.update(initial, search: search)
        XCTAssertTrue(model.handle(.dismiss, input: input))
        model.update(nil, search: search, enabled: false)
        model.update(initial, search: search)
        XCTAssertNil(model.query)
        let changed = ComposerMentionQuery(query: "a", range: NSRange(location: 0, length: 2))
        model.update(changed, search: search)
        XCTAssertEqual(model.query, changed)
        model.dismiss()
    }
}
