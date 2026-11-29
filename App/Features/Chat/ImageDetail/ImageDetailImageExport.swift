import ChahuaAPI
import Foundation
import ImageIO
import UniformTypeIdentifiers

#if os(iOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

/// An original image and a full-size, oriented still fallback for bitmap-only consumers.
nonisolated struct ImageDetailImageExport: Sendable {
    let data: Data
    let typeIdentifier: String
    let fileName: String
    private let bitmap: Data?
    private let bitmapTypeIdentifier: String

    @MainActor
    static func prepare(from item: MessageImageItem, mediaContext: AppMediaContext?) async throws
        -> Self
    {
        guard item.isImage, item.state == .available else {
            throw ImageDetailImageExportError.couldNotPrepare
        }
        let original = try await ImageDetailOriginal.prepare(from: item, mediaContext: mediaContext)
        defer { original.removeTemporaryFile() }
        let url = original.url
        let fileName = item.fileName
        let work = Task.detached(priority: .userInitiated) {
            try read(url: url, fileName: fileName)
        }
        do {
            let result = try await withTaskCancellationHandler(
                operation: { try await work.value }, onCancel: { work.cancel() })
            try Task.checkCancellation()
            return result
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw ImageDetailImageExportError.couldNotPrepare
        }
    }

    private static func read(url: URL, fileName: String) throws -> Self {
        try Task.checkCancellation()
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let type = CGImageSourceGetType(source), CGImageSourceGetCount(source) > 0,
            UTType(type as String)?.conforms(to: .image) == true
        else { throw ImageDetailImageExportError.couldNotPrepare }
        #if os(macOS)
            let bitmapType = UTType.tiff.identifier
        #else
            let bitmapType = UTType.png.identifier
        #endif
        let typeIdentifier = type as String
        var bitmap: Data?
        if typeIdentifier != bitmapType {
            guard
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                    as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int,
                let height = properties[kCGImagePropertyPixelHeight] as? Int
            else { throw ImageDetailImageExportError.couldNotPrepare }
            // ImageIO's thumbnail API applies orientation. The original pixel bound
            // keeps this fallback full-size; it is not the viewer's downsampled tile.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            ]
            guard
                let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { throw ImageDetailImageExportError.couldNotPrepare }
            let output = NSMutableData()
            guard
                let destination = CGImageDestinationCreateWithData(
                    output, bitmapType as CFString, 1, nil)
            else { throw ImageDetailImageExportError.couldNotPrepare }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else {
                throw ImageDetailImageExportError.couldNotPrepare
            }
            bitmap = output as Data
        }
        try Task.checkCancellation()
        return Self(
            data: data, typeIdentifier: typeIdentifier, fileName: fileName, bitmap: bitmap,
            bitmapTypeIdentifier: bitmapType)
    }

    #if os(macOS)
        @MainActor
        func makePasteboardItem() -> NSPasteboardItem {
            let item = NSPasteboardItem()
            item.setData(data, forType: .init(typeIdentifier))
            if let bitmap { item.setData(bitmap, forType: .init(bitmapTypeIdentifier)) }
            return item
        }

        @MainActor
        func copyToPasteboard() throws {
            try Task.checkCancellation()
            let board = NSPasteboard.general
            board.clearContents()
            guard board.writeObjects([makePasteboardItem()]) else {
                throw ImageDetailImageExportError.couldNotPrepare
            }
        }
    #elseif os(iOS)
        @MainActor
        func pasteboardRepresentations() -> [String: Data] {
            var representations = [typeIdentifier: data]
            if let bitmap { representations[bitmapTypeIdentifier] = bitmap }
            return representations
        }

        @MainActor
        func copyToPasteboard() throws {
            try Task.checkCancellation()
            UIPasteboard.general.setItems([pasteboardRepresentations()])
        }

        @MainActor
        func makeItemProvider() -> NSItemProvider {
            let provider = NSItemProvider()
            provider.suggestedName = fileName
            // Register the animated/original representation first. UIKit can request
            // a still PNG only when the destination cannot accept that original type.
            provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .all)
            {
                completion in
                completion(data, nil)
                return nil
            }
            if let bitmap {
                provider.registerDataRepresentation(
                    forTypeIdentifier: bitmapTypeIdentifier, visibility: .all
                ) { completion in
                    completion(bitmap, nil)
                    return nil
                }
            }
            return provider
        }
    #endif
}

private enum ImageDetailImageExportError: LocalizedError {
    case couldNotPrepare

    var errorDescription: String? {
        AppLanguage.localized("The image couldn’t be prepared. Please try again.")
    }
}
