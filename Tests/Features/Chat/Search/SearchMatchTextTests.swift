import Foundation
import XCTest

@testable import chahua_apple

@MainActor
final class SearchMatchTextTests: XCTestCase {
    func testHighlightsAllCaseAndDiacriticInsensitiveMatches() {
        let text = "Desirée met DESIRÉE in the café"
        let highlighted = SearchMatchText.highlighted(text, query: "desiree")
        XCTAssertEqual(String(highlighted.characters), text)
        XCTAssertEqual(boldParts(highlighted), ["Desirée", "DESIRÉE"])
    }

    func testChineseAndEmojiPreserveGraphemes() {
        let text = "周末和👩🏽‍💻去徒步 🥾"
        for match in ["周末", "👩🏽‍💻", "🥾"] {
            let highlighted = SearchMatchText.highlighted(text, query: match)
            XCTAssertEqual(String(highlighted.characters), text)
            XCTAssertEqual(boldParts(highlighted), [match])
        }
        let decomposed = "Cafe\u{301}"
        let highlighted = SearchMatchText.highlighted(decomposed, query: "e")
        XCTAssertEqual(
            Array(String(highlighted.characters).unicodeScalars), Array(decomposed.unicodeScalars))
        XCTAssertEqual(boldParts(highlighted), ["e\u{301}"])
    }

    func testEmptyOrNonmatchingQueryDoesNotBold() {
        let text = "周末🥾"
        for query in ["", "des"] {
            let highlighted = SearchMatchText.highlighted(text, query: query)
            XCTAssertEqual(String(highlighted.characters), text)
            XCTAssertTrue(boldParts(highlighted).isEmpty)
        }
    }

    private func boldParts(_ text: AttributedString) -> [String] {
        text.runs.compactMap { run in
            guard run.inlinePresentationIntent == .stronglyEmphasized else { return nil }
            return String(text.characters[run.range])
        }
    }
}
