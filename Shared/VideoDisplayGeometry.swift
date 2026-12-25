import AVFoundation
import CoreGraphics

/// The upload keeps the original bytes. Report the displayed dimensions rather
/// than the encoded dimensions, including movie-level rotation on top of the track.
nonisolated enum VideoDisplayGeometry {
    static func size(asset: AVAsset, track: AVAssetTrack) async throws -> CGSize {
        let size = try await track.load(.naturalSize)
        let trackTransform = try await track.load(.preferredTransform)
        let movieTransform = try await asset.load(.preferredTransform)
        return displaySize(size, track: trackTransform, movie: movieTransform)
    }

    static func displaySize(_ size: CGSize, track: CGAffineTransform, movie: CGAffineTransform)
        -> CGSize
    {
        CGRect(origin: .zero, size: size).applying(track.concatenating(movie)).standardized.size
    }

    static func poster(asset: AVAsset, maximum: Int) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximum, height: maximum)
        let image = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await generator.image(at: .zero).image
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
        try Task.checkCancellation()
        // The generator applies track matrices only. Movie translations refer to
        // full-size pixels, so rebase the transformed thumbnail at the origin.
        let movie = try await asset.load(.preferredTransform)
        guard !movie.isIdentity else { return image }
        let source = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let bounds = source.applying(movie).standardized
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width >= 1, bounds.height >= 1
        else {
            return image
        }
        let scale = min(1, CGFloat(maximum) / max(bounds.width, bounds.height))
        let width = max(1, Int((scale * bounds.width).rounded()))
        let height = max(1, Int((scale * bounds.height).rounded()))
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return image }
        // Movie matrices use a top-left origin, unlike a Core Graphics bitmap.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        context.concatenate(movie)
        context.translateBy(x: 0, y: source.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: source)
        return context.makeImage() ?? image
    }
}
