#if os(iOS)
    import UIKit
    import XCTest

    @testable import chahua_apple

    @MainActor
    final class ConversationScreenshotScrollGeometryTests: XCTestCase {
        func testViewportTracksBothAxesOfAZoomedImage() {
            let viewport = ConversationScreenshotScrollGeometry.viewport(
                offset: CGPoint(x: 200, y: 1500),
                viewportSize: CGSize(width: 400, height: 600),
                contentSize: CGSize(width: 800, height: 4000))
            XCTAssertEqual(viewport.minX, 0.25, accuracy: 0.0001)
            XCTAssertEqual(viewport.minY, 0.375, accuracy: 0.0001)
            XCTAssertEqual(viewport.width, 0.5, accuracy: 0.0001)
            XCTAssertEqual(viewport.height, 0.15, accuracy: 0.0001)
        }

        func testNavigatorCentersAndClampsAtImageEdges() {
            let viewportSize = CGSize(width: 300, height: 500)
            let contentSize = CGSize(width: 1200, height: 7200)
            XCTAssertEqual(
                ConversationScreenshotScrollGeometry.offset(
                    centering: CGPoint(x: 0.5, y: 0.5), viewportSize: viewportSize,
                    contentSize: contentSize, insets: .zero),
                CGPoint(x: 450, y: 3350))
            XCTAssertEqual(
                ConversationScreenshotScrollGeometry.offset(
                    centering: CGPoint(x: -1, y: 2), viewportSize: viewportSize,
                    contentSize: contentSize, insets: .zero),
                CGPoint(x: 0, y: 6700))
        }

        func testShortImageStaysCenteredAndFullyVisible() {
            let viewportSize = CGSize(width: 400, height: 600)
            let contentSize = CGSize(width: 200, height: 100)
            let offset = ConversationScreenshotScrollGeometry.offset(
                centering: CGPoint(x: 1, y: 1), viewportSize: viewportSize,
                contentSize: contentSize,
                insets: UIEdgeInsets(top: 250, left: 100, bottom: 250, right: 100))
            XCTAssertEqual(offset, CGPoint(x: -100, y: -250))
            XCTAssertEqual(
                ConversationScreenshotScrollGeometry.viewport(
                    offset: offset, viewportSize: viewportSize, contentSize: contentSize),
                CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }
#endif
