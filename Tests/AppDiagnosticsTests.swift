import XCTest

@testable import chahua_apple

final class AppDiagnosticsTests: XCTestCase {
    func testExportExpiresOldEventsWithoutAnotherWrite() throws {
        let diagnostics = AppDiagnostics(maxAge: .seconds(60))
        let start = ContinuousClock.now
        diagnostics.record(.app, "expired", at: start)
        diagnostics.record(.http, "still recent", at: start + .seconds(30))

        let snapshot = try XCTUnwrap(
            String(data: diagnostics.snapshot(at: start + .seconds(61)), encoding: .utf8))
        XCTAssertFalse(snapshot.contains("expired"))
        XCTAssertTrue(snapshot.contains("[http] still recent"))
        XCTAssertTrue(diagnostics.snapshot(at: start + .seconds(91)).isEmpty)
    }

    func testByteLimitKeepsNewestWholeUTF8EventsAndRejectsOversizedEvent() throws {
        let diagnostics = AppDiagnostics(maxBytes: 150)
        let first = "evicted " + String(repeating: "一", count: 15)
        let second = "older " + String(repeating: "二", count: 10)
        let newest = "newest " + String(repeating: "三", count: 10)
        diagnostics.record(.http, first)
        diagnostics.record(.http, second)
        diagnostics.record(.timeline, newest)
        diagnostics.record(.app, String(repeating: "oversized", count: 140))

        let data = diagnostics.snapshot()
        let snapshot = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertLessThanOrEqual(data.count, 150)
        let lines = snapshot.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.first?.hasSuffix(second) == true)
        XCTAssertTrue(lines.last?.hasSuffix(newest) == true)
    }

    func testJSONExportPreservesEventBoundariesAndExcludesPrivateIdentifiers() throws {
        let diagnostics = AppDiagnostics()
        diagnostics.record(.app, "old session")
        diagnostics.clear()
        diagnostics.record(
            .timeline, AppDiagnostics.scope(chatID: "private-chat", threadID: "private-thread"))
        diagnostics.record(.http, "status=403")
        let data = try diagnostics.jsonReport(version: "1.0", build: "42", platform: "iOS")
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(report["build"] as? String, "42")
        let events = try XCTUnwrap(report["events"] as? [String])
        XCTAssertEqual(events.count, 2)
        XCTAssertFalse(events.joined().contains("private-"))
        XCTAssertTrue(events.last?.hasSuffix("[http] status=403") == true)
    }

    func testClearingDropsPriorEventsWithoutDisablingCapture() throws {
        let diagnostics = AppDiagnostics()
        diagnostics.record(.timeline, "previous account")
        diagnostics.clear()
        diagnostics.record(.app, "signed out")
        let snapshot = try XCTUnwrap(String(data: diagnostics.snapshot(), encoding: .utf8))
        XCTAssertFalse(snapshot.contains("previous account"))
        XCTAssertTrue(snapshot.contains("[app] signed out"))
    }
}
