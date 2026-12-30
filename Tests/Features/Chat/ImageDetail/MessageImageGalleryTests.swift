import ChahuaAPI
import Foundation
import XCTest

@testable import chahua_apple

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

@MainActor
final class MessageImageGalleryTests: XCTestCase {
    func testTextPreviewUsesNormalizedMIMEAndLeavesVisualMediaToViewer() {
        for type in [
            " Text/HTML; charset=utf-8", "application/x-shellscript", "application/x-python",
            "application/yaml", "application/ld+json", "application/atom+xml",
            "application/x-httpd-php", "application/typescript",
        ] {
            XCTAssertTrue(AttachmentTextPreview.supports(type), type)
        }
        for type in [
            "image/svg+xml", "video/mp4", "audio/wav", "application/pdf",
            "application/octet-stream", "application/zip",
        ] {
            XCTAssertFalse(AttachmentTextPreview.supports(type), type)
        }
    }

    func testMixedAttachmentsKeepMediaInMessageOrderAndSkipFiles() throws {
        let attachments = [
            item("first", "image/jpeg"), item("video", "Video/MP4"),
            item("document", "application/pdf"), item("selected", "image/png"),
        ]
        let gallery = try XCTUnwrap(
            MessageImageGallery(messageID: "message", items: attachments, selectedID: "selected"))
        XCTAssertEqual(gallery.items.map(\.id), ["first", "video", "selected"])
        XCTAssertEqual(gallery.items[gallery.selectedIndex].id, "selected")
        let fromVideo = try XCTUnwrap(
            MessageImageGallery(messageID: "message", items: attachments, selectedID: "video"))
        XCTAssertEqual(fromVideo.selectedIndex, 1)
        XCTAssertNil(
            MessageImageGallery(messageID: "message", items: attachments, selectedID: "document"))
        XCTAssertNil(
            MessageImageGallery(messageID: "message", items: attachments, selectedID: "missing"))
    }

    func testUnavailableSelectionCannotOpenButGalleryRetainsEveryMediaPosition() throws {
        let unavailable = MessageImageItem(
            id: "missing", url: URL(string: "https://example.com/cached"), contentType: "video/mp4",
            fileName: "cached.mp4", width: 640, height: 480, state: .unavailable)
        let missingImage = MessageImageItem(
            id: "missing-image", url: URL(string: "https://example.com/cached-image"),
            contentType: "image/jpeg", fileName: "cached.jpg", width: nil, height: nil,
            state: .unavailable)
        let items = [
            item("first", "image/jpeg"), unavailable, item("document", "application/pdf"),
            missingImage, item("last", "video/mp4"),
        ]
        XCTAssertNil(MessageImageGallery(messageID: "message", items: items, selectedID: "missing"))
        XCTAssertNil(
            MessageImageGallery(messageID: "message", items: items, selectedID: "missing-image"))
        let gallery = try XCTUnwrap(
            MessageImageGallery(messageID: "message", items: items, selectedID: "last"))
        XCTAssertEqual(gallery.items.map(\.id), ["first", "missing", "missing-image", "last"])
        XCTAssertEqual(
            gallery.items.map(\.state), [.available, .unavailable, .unavailable, .available])
        XCTAssertEqual(gallery.selectedIndex, 3)
        XCTAssertEqual(unavailable.pixelSize, CGSize(width: 640, height: 480))
    }

    func testTimelineGalleryPropagatesServerStateAndRejectsUnavailableInitialSlot() throws {
        let message = try TimelineTestFixtures.message(id: 1, at: 0)
            .replacingAttachments([
                AttachmentResponse(
                    id: "missing", url: "https://example.com/missing", kind: "video/mp4",
                    size: 42, fileName: "missing.mp4", state: .unavailable),
                AttachmentResponse(
                    id: "available", url: "https://example.com/available", kind: "image/jpeg",
                    size: 42, fileName: "available.jpg"),
            ])
        XCTAssertNil(MessageImageGallery(entry: .remote(message), attachmentIndex: 0))
        let gallery = try XCTUnwrap(
            MessageImageGallery(entry: .remote(message), attachmentIndex: 1))
        XCTAssertEqual(gallery.items.map(\.id), ["missing", "available"])
        XCTAssertEqual(gallery.items.map(\.state), [.unavailable, .available])
        XCTAssertEqual(gallery.selectedIndex, 1)
    }

    func testLiveMetadataRefreshPreservesGalleryIdentityAndPosition() throws {
        let presenter = ImageDetailPresenter()
        var gallery = try XCTUnwrap(
            MessageImageGallery(
                messageID: "1", items: [item("media", "video/mp4")], selectedID: "media"))
        gallery.liveChatID = "chat"
        let message = try TimelineTestFixtures.message(id: 1, at: 0)
            .replacingAttachments([
                AttachmentResponse(
                    id: "media", url: "https://example.com/media", kind: "video/mp4", size: 42,
                    fileName: "refreshed.mp4", width: 1280, height: 720, state: .unavailable)
            ])
        presenter.present(gallery)
        presenter.receive(.realtime(.messageUpdated(message)))
        let refreshed = try XCTUnwrap(presenter.gallery)
        XCTAssertEqual(refreshed.id, gallery.id)
        XCTAssertEqual(refreshed.selectedIndex, gallery.selectedIndex)
        XCTAssertEqual(refreshed.items.map(\.id), ["media"])
        XCTAssertEqual(refreshed.items[0].state, .unavailable)
        XCTAssertEqual(refreshed.items[0].fileName, "refreshed.mp4")
        XCTAssertEqual(refreshed.items[0].pixelSize, CGSize(width: 1280, height: 720))
        presenter.refresh(
            messageID: gallery.messageID,
            attachments: [
                AttachmentResponse(
                    id: "media", url: "https://example.com/refreshed", kind: "video/mp4",
                    size: 84, fileName: "available.mp4", state: .available)
            ], liveChatID: gallery.liveChatID)
        XCTAssertEqual(presenter.gallery?.id, gallery.id)
        XCTAssertEqual(presenter.gallery?.items[0].state, .available)
        XCTAssertEqual(
            presenter.gallery?.items[0].url?.absoluteString, "https://example.com/refreshed")
        presenter.dismiss()
    }

    func testSourceRecallOnlyClosesItsOwnLiveGallery() throws {
        let presenter = ImageDetailPresenter()
        let original = try TimelineTestFixtures.message(id: 1, at: 0)
            .replacingAttachments([
                AttachmentResponse(
                    id: "shared", url: "https://example.com/shared", kind: "image/jpeg",
                    size: 42, fileName: "shared.jpg")
            ])
        var source = try XCTUnwrap(
            MessageImageGallery(
                messageID: original.id.description,
                items: [item("shared", "image/jpeg")], selectedID: "shared"))
        source.liveChatID = original.chatId
        presenter.present(source)
        presenter.receive(.realtime(.messageDeleted(original)))
        XCTAssertNil(presenter.gallery)

        var captured = source
        captured.liveChatID = nil
        presenter.present(captured)
        presenter.receive(.realtime(.messageDeleted(original)))
        presenter.receive(.realtime(.messageUpdated(original.replacingAttachments([]))))
        XCTAssertEqual(presenter.gallery?.id, captured.id)
        XCTAssertEqual(presenter.gallery?.items[0].state, .available)
        presenter.refresh(
            messageID: captured.messageID,
            attachments: [
                AttachmentResponse(
                    id: "shared", url: "https://example.com/shared", kind: "image/jpeg",
                    size: 42, fileName: "shared.jpg", state: .unavailable)
            ])
        XCTAssertEqual(presenter.gallery?.items[0].state, .unavailable)
        presenter.dismiss()

        var forwarded = try XCTUnwrap(
            MessageImageGallery(
                messageID: "forwarded", items: [item("shared", "image/jpeg")], selectedID: "shared")
        )
        forwarded.liveChatID = original.chatId
        presenter.present(forwarded)
        presenter.receive(.realtime(.messageDeleted(original)))
        presenter.receive(.realtime(.messageUpdated(original.replacingAttachments([]))))
        XCTAssertEqual(presenter.gallery?.id, forwarded.id)
        XCTAssertEqual(presenter.gallery?.items[0].state, .available)
        presenter.dismiss()
    }

    func testGalleryRefreshKeepsMissingSlotsWithoutReadingMedia() throws {
        var gallery = try XCTUnwrap(
            MessageImageGallery(
                messageID: "message",
                items: [item("first", "image/jpeg"), item("last", "video/mp4")],
                selectedID: "last"))
        let id = gallery.id
        gallery.refresh(attachments: [])
        XCTAssertEqual(gallery.id, id)
        XCTAssertEqual(gallery.items.map(\.id), ["first", "last"])
        XCTAssertEqual(gallery.selectedIndex, 1)
        for item in gallery.items {
            XCTAssertEqual(item.state, .unavailable)
            let loader = ImageDetailImageLoader()
            loader.load(item, mediaContext: nil, userInitiated: true)
            XCTAssertNil(loader.image)
            XCTAssertNil(loader.failure)
            XCTAssertFalse(loader.isLoading)
        }
    }

    func testNativeViewerAcceptsRefreshedMetadataWithoutReplacingGallery() async throws {
        var gallery = try XCTUnwrap(
            MessageImageGallery(
                messageID: "message", items: [item("media", "image/jpeg")], selectedID: "media"))
        #if os(iOS)
            let viewer = ImageDetailViewControllerIOS(
                gallery: gallery, mediaContext: nil, onDismiss: {})
            viewer.loadViewIfNeeded()
            let scene = try XCTUnwrap(
                UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previousWindow = scene.windows.first(where: \.isKeyWindow)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = viewer
            UIView.performWithoutAnimation { window.makeKeyAndVisible() }
            defer {
                viewer.tearDown()
                window.isHidden = true
                window.rootViewController = nil
                previousWindow?.makeKey()
            }
        #elseif os(macOS)
            let viewer = MessageImageDetailMacView(
                gallery: gallery, mediaContext: nil, onDismiss: {})
            defer { viewer.invalidate() }
        #endif
        gallery.refresh(attachments: [
            AttachmentResponse(
                id: "media", url: "https://example.com/refreshed", kind: "image/jpeg",
                size: 42, fileName: "refreshed.jpg", width: 320, height: 240, state: .unavailable)
        ])
        viewer.updateGallery(gallery)
        let expected = AppLanguage.localized("Attachment unavailable")
        #if os(iOS)
            viewer.view.layoutIfNeeded()
            func visibleLabels(_ view: UIView) -> [String] {
                guard !view.isHidden, view.alpha > 0 else { return [] }
                return ((view as? UILabel)?.text.map { [$0] } ?? [])
                    + view.subviews.flatMap(visibleLabels)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !visibleLabels(viewer.view).contains(expected), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(visibleLabels(viewer.view).contains(expected))
            let screenshot = XCTAttachment(
                image: UIGraphicsImageRenderer(bounds: viewer.view.bounds).image {
                    viewer.view.layer.render(in: $0.cgContext)
                })
        #else
            viewer.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
            viewer.layoutSubtreeIfNeeded()
            func visibleLabels(_ view: NSView) -> [String] {
                guard !view.isHidden, view.alphaValue > 0 else { return [] }
                return ((view as? NSTextField).map { [$0.stringValue] } ?? [])
                    + view.subviews.flatMap(visibleLabels)
            }
            XCTAssertTrue(visibleLabels(viewer).contains(expected))
            let bitmap = try XCTUnwrap(viewer.bitmapImageRepForCachingDisplay(in: viewer.bounds))
            viewer.cacheDisplay(in: viewer.bounds, to: bitmap)
            let screenshot = XCTAttachment(
                data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                uniformTypeIdentifier: "public.png")
        #endif
        screenshot.name = "Unavailable gallery item after a fresh server read"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testUnavailableAudioDoesNotPrepareOrRetainPlayback() async throws {
        let message = try TimelineTestFixtures.message(id: 1, at: 0, type: .audio)
        let url = URL(string: "https://example.com/voice.ogg")!
        let controller = VoicePlaybackController.controller(for: message, url: url, reusing: nil)
        VoicePlaybackSession.shared.adopt(controller)
        let unavailable = message.replacingAttachments([
            AttachmentResponse(
                id: "voice", url: url.absoluteString, kind: "audio/ogg", size: 42,
                fileName: "voice.ogg", state: .unavailable)
        ])
        VoicePlaybackSession.shared.receive(.realtime(.messageUpdated(unavailable)))
        XCTAssertNil(VoicePlaybackSession.shared.controller)
        await controller.load(url: url)
        controller.toggle(url: url)
        XCTAssertFalse(controller.isLoading)
        XCTAssertFalse(controller.wantsPlayback)
        XCTAssertTrue(controller.waveform.isEmpty)
    }

    func testLiveAttachmentUpdateDoesNotStopCapturedAudio() throws {
        let original = try TimelineTestFixtures.message(id: 1, at: 0, type: .audio)
        let attachment = AttachmentResponse(
            id: "voice", url: "https://example.com/voice.ogg", kind: "audio/ogg", size: 42,
            fileName: "voice.ogg")
        let captured = ForwardedMessageResponse(
            originalMessageId: original.id, originalChatId: original.chatId, message: nil,
            messageType: .audio, sender: original.sender, originalCreatedAt: original.createdAt,
            attachments: [attachment]
        ).timelineMessage
        let controller = VoicePlaybackController.controller(
            for: captured, url: URL(string: attachment.url), reusing: nil)
        let session = VoicePlaybackSession.shared
        session.adopt(controller)
        defer { session.stop() }
        let unavailable = original.replacingAttachments([
            AttachmentResponse(
                id: attachment.id, url: attachment.url, kind: attachment.kind,
                size: attachment.size,
                fileName: attachment.fileName, state: .unavailable)
        ])
        session.receive(.realtime(.messageUpdated(unavailable)))
        XCTAssertTrue(session.controller === controller)
        XCTAssertNotEqual(
            VoicePlaybackSession.Identity(original), VoicePlaybackSession.Identity(captured))
    }

    private func item(_ id: String, _ kind: String) -> MessageImageItem {
        .init(
            id: id, url: URL(string: "https://example.com/\(id)"), contentType: kind,
            fileName: id, width: nil, height: nil)
    }
}
