import XCTest

@testable import chahua_apple

final class ForwardSheetLayoutTests: XCTestCase {
    func testCompactPreviewUsesContentHeightInsteadOfPickerHeight() {
        XCTAssertEqual(
            ForwardSheetLayout.fittedHeight(contentHeight: 351.2, maximumHeight: 700), 352)
        XCTAssertEqual(ForwardSheetLayout.fittedHeight(contentHeight: 260, maximumHeight: 700), 260)
    }

    func testCenteredModalGrowsUntilItUsesEightyPercentOfPresenter() {
        let maximumHeight = ForwardSheetLayout.modalHeightLimit(in: 1000)
        XCTAssertEqual(
            ForwardSheetLayout.fittedHeight(contentHeight: 740, maximumHeight: maximumHeight),
            740, "A preview that fits must not scroll at the old 700pt cap")
        XCTAssertEqual(
            ForwardSheetLayout.fittedHeight(contentHeight: 1200, maximumHeight: maximumHeight),
            800)
        let smallerLimit = ForwardSheetLayout.modalHeightLimit(in: 500)
        XCTAssertEqual(
            ForwardSheetLayout.fittedHeight(contentHeight: 520, maximumHeight: smallerLimit),
            400)
    }

    func testHalfHeightRequiresAllContentToFit() {
        XCTAssertTrue(ForwardSheetLayout.fitsHalfHeight(contentHeight: 350, fullHeight: 760))
        XCTAssertTrue(ForwardSheetLayout.fitsHalfHeight(contentHeight: 380, fullHeight: 760))
        XCTAssertFalse(ForwardSheetLayout.fitsHalfHeight(contentHeight: 381, fullHeight: 760))
        XCTAssertFalse(ForwardSheetLayout.fitsHalfHeight(contentHeight: 350, fullHeight: 0))
        XCTAssertFalse(ForwardSheetLayout.fitsHalfHeight(contentHeight: 0, fullHeight: 760))
    }
}
