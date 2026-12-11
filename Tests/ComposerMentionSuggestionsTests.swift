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
            model.update(query, search: nil, input: input, canMentionEveryone: true)
            XCTAssertTrue(model.offersEveryone)
            XCTAssertNil(model.selectedTarget)
            XCTAssertTrue(model.handle(.accept, input: input))
            XCTAssertNil(model.selectedTarget)
            XCTAssertTrue(model.handle(.down, input: input))
            XCTAssertEqual(model.selectedTarget, .everyone)
            model.update(query, search: nil, input: input, canMentionEveryone: false)
            XCTAssertNil(model.selectedTarget)
            XCTAssertFalse(model.handle(.accept, input: input))
        }
        let unrelated = ComposerMentionQuery(query: "ada", range: NSRange(location: 0, length: 4))
        model.update(unrelated, search: nil, input: input, canMentionEveryone: true)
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
        model.update(query, search: search, input: input)
        await fulfillment(of: [results], timeout: 2)
        XCTAssertEqual(model.selectedTarget, .member(42))
        model.update(query, search: search, input: input, canMentionEveryone: true)
        XCTAssertEqual(model.selectedTarget, .member(42))
        XCTAssertTrue(model.handle(.up, input: input))
        XCTAssertEqual(model.selectedTarget, .everyone)
        XCTAssertTrue(model.handle(.down, input: input))
        XCTAssertEqual(model.selectedTarget, .member(42))
    }

    func testLateSearchCannotReplaceNewQueryOrReopenDismissedPicker() async throws {
        let input = ComposerInputState()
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
            .init(query: "a", range: NSRange(location: 0, length: 2)), search: search, input: input)
        await fulfillment(of: [firstStarted], timeout: 2)
        model.update(
            .init(query: "b", range: NSRange(location: 0, length: 2)), search: search, input: input)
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

    func testEscapeStaysDismissedUntilTheCaretQueryChanges() {
        let input = ComposerInputState()
        let model = ComposerMentionSuggestionsModel()
        let search: ComposerMemberSearch = { _ in [] }
        let initial = ComposerMentionQuery(query: "", range: NSRange(location: 0, length: 1))
        model.update(initial, search: search, input: input)
        XCTAssertTrue(model.handle(.dismiss, input: input))
        model.update(nil, search: search, input: input, enabled: false)
        model.update(initial, search: search, input: input)
        XCTAssertNil(model.query)
        let changed = ComposerMentionQuery(query: "a", range: NSRange(location: 0, length: 2))
        model.update(changed, search: search, input: input)
        XCTAssertEqual(model.query, changed)
        model.dismiss()
    }
}
