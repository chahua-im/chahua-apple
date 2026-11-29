import ChahuaAPI
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import chahua_apple

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

@MainActor
final class ImageDetailImageExportTests: XCTestCase {
    func testAnimatedOriginalAndStillFallbackPreserveImageData() async throws {
        let data = try makeMediaGIF()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("gif")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        // The actual encoded format, not a stale MIME label, determines the pasteboard type.
        let item = MessageImageItem(
            id: "animated", url: url, contentType: "image/jpeg", fileName: "animated.gif",
            width: 1, height: 1)
        let export = try await ImageDetailImageExport.prepare(from: item, mediaContext: nil)
        XCTAssertEqual(export.typeIdentifier, UTType.gif.identifier)
        XCTAssertEqual(export.data, data)
        let original = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(original), 2)

        let copiedOriginal: Data?
        let copiedBitmap: Data?
        #if os(macOS)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            XCTAssertTrue(board.writeObjects([export.makePasteboardItem()]))
            copiedOriginal = board.data(forType: .init(UTType.gif.identifier))
            copiedBitmap = board.data(forType: .tiff)
            XCTAssertNotNil(NSImage(pasteboard: board))
        #else
            let representations = export.pasteboardRepresentations()
            copiedOriginal = representations[UTType.gif.identifier]
            copiedBitmap = representations[UTType.png.identifier]
            let provider = export.makeItemProvider()
            XCTAssertEqual(provider.registeredTypeIdentifiers.first, UTType.gif.identifier)
            let shared: Data = try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.gif.identifier) {
                    data, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: CocoaError(.fileReadUnknown))
                    }
                }
            }
            XCTAssertEqual(shared, data)
        #endif
        XCTAssertEqual(copiedOriginal, data)
        let bitmap = try XCTUnwrap(
            CGImageSourceCreateWithData(try XCTUnwrap(copiedBitmap) as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(bitmap), 1)
        let originalFrame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(original, 0, nil))
        let bitmapFrame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(bitmap, 0, nil))
        XCTAssertEqual(bitmapFrame.width, originalFrame.width)
        XCTAssertEqual(bitmapFrame.height, originalFrame.height)
    }

    func testFullResolutionExportIgnoresViewerTileDimensions() async throws {
        let data = try makeMediaPNG(red: 10, green: 20, blue: 30, width: 640, height: 320)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("png")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let item = MessageImageItem(
            id: "image", url: url, contentType: "image/png", fileName: "image.png",
            width: 16, height: 8)
        let export = try await ImageDetailImageExport.prepare(from: item, mediaContext: nil)
        XCTAssertEqual(export.data, data)
        let bitmapData: Data
        #if os(macOS)
            bitmapData = try XCTUnwrap(export.makePasteboardItem().data(forType: .tiff))
        #else
            bitmapData = try XCTUnwrap(export.pasteboardRepresentations()[UTType.png.identifier])
        #endif
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bitmapData as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 640)
        XCTAssertEqual(image.height, 320)
    }

    func testUnavailableMediaAndVideosCannotExportEvenWithReadableImageBytes() async throws {
        let data = try makeMediaPNG(red: 10, green: 20, blue: 30)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        for item in [
            MessageImageItem(
                id: "unavailable", url: url, contentType: "image/png", fileName: "image.png",
                width: nil, height: nil, state: .unavailable),
            MessageImageItem(
                id: "video", url: url, contentType: "video/mp4", fileName: "video.mp4",
                width: nil, height: nil),
        ] {
            do {
                _ = try await ImageDetailImageExport.prepare(from: item, mediaContext: nil)
                XCTFail("Unavailable media and video must not be exported as images")
            } catch {}
        }
    }

    func testRemoteOriginalRequiresDownloadPermissionInsteadOfUsingAPreview() async throws {
        let item = MessageImageItem(
            id: "remote", url: URL(string: "https://image.invalid/original.png"),
            contentType: "image/png", fileName: "original.png", width: 16, height: 16)
        do {
            _ = try await ImageDetailImageExport.prepare(from: item, mediaContext: nil)
            XCTFail("No original or network permission is available")
        } catch {
            XCTAssertEqual(
                error.localizedDescription, AppLanguage.localized("Media not downloaded"))
        }
    }
}
