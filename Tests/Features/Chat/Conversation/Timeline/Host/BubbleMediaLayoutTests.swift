import ChahuaAPI
import Foundation
import SwiftUI
import XCTest

@testable import chahua_apple

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

@MainActor
final class BubbleMediaLayoutTests: XCTestCase {
    func testNativePendingMediaLoadsAndOpensOrderedLocalSlots() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let firstURL = directory.appendingPathComponent("first.png")
        let secondURL = directory.appendingPathComponent("second.png")
        let red = try makeMediaPNG(red: 255, green: 0, blue: 0)
        let blue = try makeMediaPNG(red: 0, green: 0, blue: 255)
        try red.write(to: firstURL)
        try blue.write(to: secondURL)
        let first = LocalOutgoingAttachment(
            id: "first", generation: "generation", position: 0,
            sourcePath: firstURL.path, previewPath: firstURL.path, fileName: "first.png",
            mimeType: "image/png", width: 16, height: 16, byteCount: Int64(red.count),
            attachmentID: "uploaded")
        let second = LocalOutgoingAttachment(
            id: "second", generation: "generation", position: 1,
            sourcePath: secondURL.path, previewPath: secondURL.path, fileName: "second.png",
            mimeType: "image/png", width: 16, height: 16, byteCount: Int64(blue.count))
        var pending = TimelineTestFixtures.pending(
            id: "preparing-native", phase: .preparing(progress: ["second": 0.5]))
        pending.attachments = [first, second]
        let row = TimelineRow.message(
            .init(
                entry: .pending(pending), isOutgoing: true, groupPosition: .middle,
                showsSenderName: false))
        let environment = TimelineLayoutEnvironment.current(timelineWidth: 400)
        let presentation = TimelineRowPresentation.make(
            row: row, currentUserID: 1, isThreadTimeline: false, environment: environment)
        let layout = TimelineLayoutEngine().layout(presentation, environment: environment)
        let frame = try XCTUnwrap(layout.frames[.media])
        let media = TimelineMediaView(frame: CGRect(origin: .zero, size: frame.size))
        var opened: [MessageImageGallery] = []
        media.bind(
            .init(
                presentation: presentation, layout: layout, context: .init(currentUserID: 1),
                actions: .init(openMedia: { opened.append($0) }), mediaContext: nil))
        #if os(macOS)
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 420, height: 460),
                styleMask: [.titled], backing: .buffered, defer: false)
            // Headless window transitions can retain NSAnimation dispatch workers.
            // These tests need a real window, but do not test its opening/closing animation.
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(media)
            window.orderFront(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            func images(in view: NSView) -> [TimelineImageView] {
                (view as? TimelineImageView).map { [$0] }
                    ?? view.subviews.flatMap { images(in: $0) }
            }
        #else
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
            let window = UIWindow(windowScene: scene)
            let controller = UIViewController()
            window.rootViewController = controller
            controller.view.addSubview(media)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            func images(in view: UIView) -> [TimelineImageView] {
                (view as? TimelineImageView).map { [$0] }
                    ?? view.subviews.flatMap { images(in: $0) }
            }
        #endif
        defer {
            media.clear()
            #if os(macOS)
                window.close()
            #else
                window.isHidden = true
                window.rootViewController = nil
            #endif
            try? FileManager.default.removeItem(at: directory)
        }
        let imageViews = images(in: media)
        XCTAssertEqual(imageViews.count, 2)
        let loaded = expectation(description: "Both native outbox thumbnails load")
        loaded.expectedFulfillmentCount = 2
        for image in imageViews {
            var didLoad = false
            image.onImageAvailabilityChanged = { available in
                guard available, !didLoad else { return }
                didLoad = true
                loaded.fulfill()
            }
        }
        media.setVisible(true)
        await fulfillment(of: [loaded], timeout: 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))
        #if os(macOS)
            for tile in media.subviews.compactMap({ $0 as? NSButton }) { tile.performClick(nil) }
            let bitmap = try XCTUnwrap(media.bitmapImageRepForCachingDisplay(in: media.bounds))
            media.cacheDisplay(in: media.bounds, to: bitmap)
            let capture = XCTAttachment(
                data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                uniformTypeIdentifier: "public.png")
        #else
            for tile in media.subviews.compactMap({ $0 as? UIControl }) {
                tile.sendActions(for: .touchUpInside)
            }
            let capture = XCTAttachment(
                image: UIGraphicsImageRenderer(bounds: media.bounds).image { _ in
                    media.drawHierarchy(in: media.bounds, afterScreenUpdates: true)
                })
        #endif
        XCTAssertEqual(opened.map(\.selectedIndex), [0, 1])
        XCTAssertEqual(opened.first?.items.map(\.id), ["first", "second"])
        XCTAssertEqual(opened.first?.items.first?.url, firstURL)
        XCTAssertEqual(opened.last?.items.last?.url, secondURL)
        capture.name = "Preparing outbox media in saved order"
        capture.lifetime = .keepAlways
        add(capture)
    }

    func testPendingSelectionKeepsOrderDimensionsAndLocalGallerySources() throws {
        let uploaded = LocalOutgoingAttachment(
            id: "uploaded-slot", generation: "generation", position: 0,
            sourcePath: "/tmp/uploaded.png", previewPath: "/tmp/uploaded-preview.png",
            fileName: "uploaded.png", mimeType: "image/png", width: 640, height: 480, byteCount: 1,
            attachmentID: "uploaded")
        let local = LocalOutgoingAttachment(
            id: "local", generation: "generation", position: 1,
            sourcePath: "/tmp/local.png", previewPath: "/tmp/local-preview.png",
            fileName: "local.png", mimeType: "image/png", width: 300, height: 600, byteCount: 1)
        var pending = TimelineTestFixtures.pending(
            id: "media", phase: .preparing(progress: ["local": 0.5]))
        pending.attachments = [uploaded, local]
        let entry = ConversationTimelineEntry.pending(pending)
        XCTAssertEqual(entry.mediaAttachments.map(\.id), ["uploaded-slot", "local"])
        XCTAssertEqual(
            entry.mediaAttachments.map(\.mediaDimensions),
            [CGSize(width: 640, height: 480), CGSize(width: 300, height: 600)])
        let gallery = try XCTUnwrap(
            BubbleMediaLayout.gallery(for: entry.mediaAttachments, availableWidth: 300))
        XCTAssertEqual(gallery.cells.map(\.attachment.id), ["uploaded-slot", "local"])
        let viewer = try XCTUnwrap(MessageImageGallery(entry: entry, attachmentIndex: 1))
        XCTAssertEqual(viewer.messageID, "media")
        XCTAssertEqual(viewer.items.map(\.id), ["uploaded-slot", "local"])
        XCTAssertEqual(viewer.items[0].url, URL(fileURLWithPath: uploaded.uploadPath))
        XCTAssertEqual(viewer.items[1].url, URL(fileURLWithPath: local.uploadPath))
        XCTAssertEqual(viewer.selectedIndex, 1)
        let environment = TimelineLayoutEnvironment.current(timelineWidth: 400)
        let presentation = TimelineRowPresentation.make(
            row: .message(
                .init(
                    entry: entry, isOutgoing: true, groupPosition: .single,
                    showsSenderName: false)),
            currentUserID: 1, isThreadTimeline: false, environment: environment)
        let layout = TimelineLayoutEngine().layout(presentation, environment: environment)
        XCTAssertNotNil(layout.frames[.media])
        XCTAssertEqual(layout.mediaFrames.count, 2)
        XCTAssertTrue(
            presentation.layoutKey.sections.contains(
                .media(entry.mediaAttachments.map(\.mediaDimensions), category: "gallery")))
    }

    func testMovieRotationCanApplyOrUndoTrackRotation() {
        let size = CGSize(width: 1920, height: 1080)
        let turn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        XCTAssertEqual(
            VideoDisplayGeometry.displaySize(size, track: .identity, movie: turn),
            CGSize(width: 1080, height: 1920))
        XCTAssertEqual(
            VideoDisplayGeometry.displaySize(size, track: turn, movie: turn.inverted()), size)
    }

    func testPortraitAndStackScaleTogetherAfterGutters() throws {
        let items = [
            try attachment(id: "portrait", width: 1, height: 2),
            try attachment(id: "top", width: 1, height: 1),
            try attachment(id: "bottom", width: 1, height: 1),
        ]
        for width in [CGFloat(200), CGFloat(600)] {
            let album = try XCTUnwrap(BubbleMediaLayout.gallery(for: items, resolvedWidth: width))
            let frames = album.cells.map(\.frame)
            XCTAssertEqual(frames[0].height, album.size.height)
            XCTAssertEqual(frames[1].minX, frames[0].maxX + 2)
            XCTAssertEqual(frames[2].minY, frames[1].maxY + 2)
            XCTAssertEqual(frames[2].maxX, width)
            XCTAssertEqual(frames[2].height, frames[2].width, accuracy: 0.001)
        }
    }

    func testPendingVideoOpensOriginalRatherThanPosterFromComposerAndTimeline() throws {
        let video = LocalOutgoingAttachment(
            id: "video", generation: "g", position: 0, sourcePath: "/tmp/portrait.mov",
            previewPath: "/tmp/poster.jpg", fileName: "portrait.mov", mimeType: "video/quicktime",
            width: 1080, height: 1920, byteCount: 42)
        var pending = TimelineTestFixtures.pending(id: "video")
        pending.attachments = [video]
        let composer = try XCTUnwrap(
            MessageImageGallery(attachments: [video], selectedID: video.id))
        let timeline = try XCTUnwrap(
            MessageImageGallery(entry: .pending(pending), attachmentIndex: 0))
        XCTAssertEqual(composer.items, timeline.items)
        let item = try XCTUnwrap(timeline.items.first)
        XCTAssertTrue(item.isVideo)
        XCTAssertEqual(item.url, URL(fileURLWithPath: video.sourcePath))
        XCTAssertEqual(item.pixelSize, CGSize(width: 1080, height: 1920))
    }

    func testFileExpansionRestoresHiddenAudioAndDoesNotCoverLastFileWithStatus() throws {
        let files = (0..<5).map { index in
            AttachmentResponse(
                id: "\(index)", url: "https://example.test/\(index)",
                kind: index == 4 ? "audio/mp4" : "application/pdf", size: 24,
                fileName: "item\(index)")
        }
        let message = try TimelineTestFixtures.message(id: 18, at: 0, type: .file, text: "")
            .replacingAttachments(files)
        let environment = TimelineLayoutEnvironment.current(timelineWidth: 400)
        let cache = TimelineLayoutCache()
        func layout(expanded: Bool) -> TimelineRowLayout {
            let row = TimelineMessageRow(
                entry: .remote(message), isOutgoing: false,
                groupPosition: .single, showsSenderName: false,
                displayOptions: .init(filesExpanded: expanded))
            let presentation = TimelineRowPresentation.make(
                row: .message(row), currentUserID: 1,
                isThreadTimeline: false, environment: environment)
            return cache.layout(for: presentation, environment: environment)
        }
        let collapsed = layout(expanded: false)
        let expanded = layout(expanded: true)
        XCTAssertEqual(collapsed.mediaFrames.count, 3)
        XCTAssertEqual(expanded.mediaFrames.count, files.count)
        XCTAssertEqual(layout(expanded: false).mediaFrames, collapsed.mediaFrames)
        let audio = try XCTUnwrap(expanded.mediaFrames.last)
        XCTAssertGreaterThan(audio.height, expanded.mediaFrames[0].height)
        for layout in [collapsed, expanded] {
            let media = try XCTUnwrap(layout.frames[.media])
            let last = try XCTUnwrap(layout.mediaFrames.last)
            XCTAssertGreaterThanOrEqual(media.height - last.maxY, 44)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(layout.frames[.metadata]).minY, media.maxY)
        }
    }

    func testUncaptionedPortraitPreservesHeightAndDesktopViewportCapsIt() throws {
        let portrait = try attachment(id: "portrait", width: 800, height: 1600)
        let message = try TimelineTestFixtures.message(
            id: 8, at: 0,
            fields: ["message": NSNull()]
        ).replacingAttachments([portrait])
        let row = TimelineRow.message(
            .init(
                entry: .remote(message), isOutgoing: false,
                groupPosition: .single, showsSenderName: false))
        let cases: [(CGFloat?, CGFloat)] = [(nil, 560), (390, 390)]
        for (limit, height) in cases {
            let e = TimelineLayoutEnvironment.current(timelineWidth: 800, mediaHeightLimit: limit)
            let presentation = TimelineRowPresentation.make(
                row: row, currentUserID: 1,
                isThreadTimeline: false, environment: e)
            let layout = TimelineLayoutEngine().layout(presentation, environment: e)
            let frame = try XCTUnwrap(layout.frames[.media])
            XCTAssertEqual(frame.height, height, accuracy: 0.5)
            XCTAssertEqual(frame.width, height / 2, accuracy: 0.5)
            XCTAssertTrue(frame.contains(try XCTUnwrap(layout.frames[.metadata])))
        }
    }

    func testRemovingLastPendingSlotRemovesLayoutAndPreview() throws {
        let local = LocalOutgoingAttachment(
            id: "local", generation: "generation", position: 0,
            sourcePath: "/tmp/local.png", previewPath: "/tmp/local.png",
            fileName: "local.png", mimeType: "image/png", width: 100, height: 100, byteCount: 1)
        var pending = TimelineTestFixtures.pending(id: "empty")
        pending.attachments = [local]
        XCTAssertEqual(ConversationTimelineEntry.pending(pending).mediaAttachments, [.local(local)])
        pending.attachments = []
        let entry = ConversationTimelineEntry.pending(pending)
        XCTAssertTrue(entry.mediaAttachments.isEmpty)
        XCTAssertNil(MessageImageGallery(entry: entry, attachmentIndex: 0))
        let environment = TimelineLayoutEnvironment.current(timelineWidth: 400)
        let presentation = TimelineRowPresentation.make(
            row: .message(
                .init(
                    entry: entry, isOutgoing: true, groupPosition: .single,
                    showsSenderName: false)),
            currentUserID: 1, isThreadTimeline: false, environment: environment)
        XCTAssertNil(
            TimelineLayoutEngine().layout(presentation, environment: environment).frames[.media])
    }

    func testSmallImagesUpscaleWithoutExceedingTheAvailableLane() throws {
        let image = try attachment(id: "small", width: 40, height: 40)
        let size = try XCTUnwrap(BubbleMediaLayout.singleSize(for: image, availableWidth: 300))
        XCTAssertEqual(size.width, 120, accuracy: 0.001)
        XCTAssertEqual(size.height, 120, accuracy: 0.001)
        let narrow = try XCTUnwrap(BubbleMediaLayout.singleSize(for: image, availableWidth: 30))
        XCTAssertLessThanOrEqual(narrow.width, 30)
        XCTAssertLessThanOrEqual(narrow.height, 40)
    }

    func testInvalidGalleryDimensionsUseTheSameFallbackAsMissingDimensions() throws {
        let missing = [
            try attachment(id: "a", width: nil, height: 100),
            try attachment(id: "b", width: 200, height: 100),
        ]
        let invalid = [
            try attachment(id: "a", width: -3, height: 100),
            try attachment(id: "b", width: 200, height: 100),
        ]
        let expected = try XCTUnwrap(BubbleMediaLayout.gallery(for: missing, availableWidth: 300))
        let actual = try XCTUnwrap(BubbleMediaLayout.gallery(for: invalid, availableWidth: 300))
        XCTAssertEqual(actual.cells.map(\.frame), expected.cells.map(\.frame))
    }

    func testAsymmetricGalleryChoosesBalancedRowsAndPreservesOrdering() throws {
        let dimensions = [(250, 100), (50, 100), (150, 100), (75, 100), (200, 100), (50, 100)]
        let images = try dimensions.enumerated().map { index, dimensions in
            try attachment(id: String(index), width: dimensions.0, height: dimensions.1)
        }
        let gallery = try XCTUnwrap(BubbleMediaLayout.gallery(for: images, availableWidth: 300))
        for cell in gallery.cells {
            XCTAssertTrue(
                CGRect(origin: .zero, size: gallery.size).insetBy(dx: -0.001, dy: -0.001).contains(
                    cell.frame))
        }
        XCTAssertLessThanOrEqual(gallery.size.height, 400)
    }

    func testGalleryCapacityKeepsOverflowInTheNinthVisibleTile() throws {
        for count in [2, 3, 4, 5, 6, 7, 8, 9, 10, 20] {
            let images = try (0..<count).map {
                try attachment(id: String($0), width: 100 + $0 * 40, height: 200)
            }
            let gallery = try XCTUnwrap(BubbleMediaLayout.gallery(for: images, availableWidth: 300))
            XCTAssertEqual(gallery.cells.map(\.attachment.id), (0..<min(count, 9)).map(String.init))
            XCTAssertEqual(gallery.cells.last?.overflowCount, count > 9 ? count - 8 : 0)
            for cell in gallery.cells {
                XCTAssertGreaterThan(cell.frame.width, 0)
                XCTAssertGreaterThan(cell.frame.height, 0)
                XCTAssertLessThanOrEqual(cell.frame.maxX, 300.001)
                XCTAssertLessThanOrEqual(cell.frame.maxY, gallery.size.height + 0.001)
                XCTAssertEqual(
                    cell.frame.width / cell.frame.height,
                    CGFloat(cell.attachment.width!) / CGFloat(cell.attachment.height!),
                    accuracy: 0.001)
            }
        }
    }

    private func attachment(id: String, width: Int?, height: Int?) throws -> AttachmentResponse {
        let object: [String: Any] = [
            "id": id, "url": "https://example.invalid/\(id).png", "kind": "image/png", "size": 1,
            "fileName": "\(id).png", "width": width as Any? ?? NSNull(),
            "height": height as Any? ?? NSNull(),
        ]
        return try JSONDecoder().decode(
            AttachmentResponse.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
