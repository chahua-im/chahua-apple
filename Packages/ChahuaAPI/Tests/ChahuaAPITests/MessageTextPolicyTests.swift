import Foundation
import XCTest

@testable import ChahuaAPI

final class MessageTextPolicyTests: XCTestCase {
    func testUTF8BoundariesCountTrimmedWireTextInsteadOfDisplayNames() throws {
        let threshold = String(repeating: "茶", count: 4096)
        XCTAssertNil(MessageTextPolicy.Prompt(text: " \n" + threshold + "  "))
        let prompt = try XCTUnwrap(
            MessageTextPolicy.Prompt(
                text: threshold + "@[uid:123]", convertibleText: "@Ada\n" + threshold,
                fallback: "Message"))
        XCTAssertEqual(prompt.fileName, "@Ada.txt")
        XCTAssertFalse(prompt.oversized)
        let maximum = String(repeating: "é", count: 32768)
        try MessageTextPolicy.validate(maximum)
        XCTAssertEqual(MessageTextPolicy.Prompt(text: maximum)?.oversized, false)
        let oversized = try XCTUnwrap(MessageTextPolicy.Prompt(text: maximum + "!"))
        XCTAssertTrue(oversized.oversized)
        XCTAssertNil(oversized.fileName)
        XCTAssertThrowsError(try MessageTextPolicy.validate(oversized.wireText)) {
            XCTAssertEqual($0 as? MessageCompositionError, .messageTooLarge)
        }
    }

    func testFileNameUsesBoundedReadableMarkdownAndWholeGraphemes() {
        let cases = [
            " \r\n\t\n # 茶话客户端开发计划\r\n正文": "茶话客户端开发计划.txt",
            "> __项目__    [文档](https://example.org/notes)\t`v2`": "项目 文档 v2.txt",
            "A:B\\C|D<>?\"*E": "A-B-C-D-E.txt",
            String(repeating: "茶", count: 65537): String(repeating: "茶", count: 24) + ".txt",
            String(repeating: "e\u{301}", count: 25): String(repeating: "e\u{301}", count: 24)
                + ".txt",
        ]
        for (source, expected) in cases {
            XCTAssertEqual(MessageTextPolicy.fileName(for: source, fallback: "Message"), expected)
        }
    }

    func testPrivateLinksAndUnsafeNamesUseLocalTime() throws {
        let now = try XCTUnwrap(
            Calendar(identifier: .gregorian).date(
                from: DateComponents(year: 2026, month: 1, day: 3, hour: 4, minute: 5, second: 6)))
        for source in [
            "```swift\ncode", "~~~js", "https://example.org/?secret", "...??", "CON", "  ",
            "[title](https://example.org/" + String(repeating: "x", count: 2048) + ")",
        ] {
            XCTAssertEqual(
                MessageTextPolicy.fileName(for: source, fallback: "消息", now: now),
                "消息-20260103-040506.txt")
        }
    }

    func testOnlyStructuredBadRequestIsMessageTooLarge() {
        let detail = Data(#"{"reason":"messageTooLarge"}"#.utf8)
        XCTAssertTrue(APIError.http(status: 400, body: detail).isMessageTooLarge)
        XCTAssertFalse(APIError.http(status: 413, body: detail).isMessageTooLarge)
        XCTAssertFalse(
            APIError.http(status: 400, body: Data("messageTooLarge".utf8)).isMessageTooLarge)
    }
}
