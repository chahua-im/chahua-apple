import ChahuaAPI
import Foundation
import XCTest

@testable import chahua_apple

@MainActor
final class TimelineLayoutPreparationTests: XCTestCase {
    func testAppendRebuildsOnlyTheNewRowAndItsRegroupedNeighbor() throws {
        let cache = TimelineRowCache(currentUserID: 1, isThreadTimeline: false)
        let environment = TimelineLayoutEnvironment.current(timelineWidth: 600)
        let earlier = try (1...3).map {
            try TimelineTestFixtures.message(id: UInt64($0), senderID: 2, at: $0)
        }
        let before = try prepare(rows(earlier), environment: environment, cache: cache)

        let appended = earlier + [try TimelineTestFixtures.message(id: 4, senderID: 2, at: 4)]
        let afterRows = rows(appended)
        let after = try prepare(afterRows, environment: environment, cache: cache)

        // The previous tail changes from .last to .middle; everything above it is unchanged.
        let tail = TimelineRowID.message(earlier[2].timelineStableKey)
        let added = TimelineRowID.message(appended[3].timelineStableKey)
        for row in afterRows where row.id != tail && row.id != added {
            XCTAssertTrue(
                try XCTUnwrap(after[row.id]) === before[row.id], "\(row.id) must be reused")
        }
        XCTAssertFalse(try XCTUnwrap(after[tail]) === before[tail])
        guard case .message(let regrouped) = try XCTUnwrap(after[tail]).row else {
            return XCTFail("Expected a message row")
        }
        XCTAssertEqual(regrouped.groupPosition, .middle)
        XCTAssertNotNil(after[added])
        XCTAssertNil(before[added])

        let resized = try prepare(
            afterRows, environment: .current(timelineWidth: 400), cache: cache)
        for row in afterRows {
            XCTAssertFalse(
                try XCTUnwrap(resized[row.id]) === after[row.id], "\(row.id) must be rebuilt")
        }
    }

    func testTallMessageEndVisibilityUsesBubbleNotRowOrReactions() throws {
        let message = try TimelineTestFixtures.message(
            id: 1, senderID: 2, at: 1,
            text: String(repeating: "Tall message with a separately visible reaction. ", count: 40),
            fields: ["reactions": [["emoji": "👍", "count": 1, "reactedByMe": false]]])
        let row = try XCTUnwrap(rows([message]).first { $0.messageID == message.id })
        let prepared = try prepare(
            [row], environment: .current(timelineWidth: 400),
            cache: TimelineRowCache(currentUserID: 1, isThreadTimeline: false))
        let layout = try XCTUnwrap(prepared[row.id]?.layout)
        let bubble = try XCTUnwrap(layout.frame(for: .bubble))
        let frame = CGRect(origin: CGPoint(x: 0, y: 100), size: layout.size)
        let end = frame.minY + bubble.maxY
        let bottomSlice = CGRect(x: 0, y: end - 20, width: 400, height: 20)
        XCTAssertTrue(
            layout.isMessageEndVisible(in: frame, viewport: bottomSlice),
            "A tall bubble need not fit, and a hidden reaction below it does not block message reads."
        )
        XCTAssertFalse(
            layout.isMessageEndVisible(in: frame, viewport: bottomSlice.offsetBy(dx: 0, dy: -1)),
            "A bubble whose end is behind the composer does not count.")
        let reaction = try XCTUnwrap(layout.reactionRegion(in: frame))
        XCTAssertFalse(
            layout.isMessageEndVisible(in: frame, viewport: reaction),
            "A visible reaction does not prove the message end above the header was seen.")
    }

    private func rows(_ messages: [MessageResponse]) -> [TimelineRow] {
        TimelineRowsBuilder(
            currentUserID: 1, calendar: Calendar(identifier: .gregorian)
        ).build(messages)
    }

    /// Few changes must complete in one display turn.
    private func prepare(
        _ rows: [TimelineRow], environment: TimelineLayoutEnvironment, cache: TimelineRowCache
    ) throws -> [TimelineRowID: PreparedRow] {
        let preparation = TimelineLayoutPreparation(
            snapshot: .init(
                revision: 0, windowRevision: 0, rows: rows, animateFollowing: false,
                pendingScroll: nil),
            environment: environment, cache: cache)
        XCTAssertTrue(preparation.advance(cache: cache))
        return preparation.rows
    }
}
