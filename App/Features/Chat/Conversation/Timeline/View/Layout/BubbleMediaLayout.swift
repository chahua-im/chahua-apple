import ChahuaAPI
import CoreGraphics
import Foundation

protocol BubbleMediaAttachment: Hashable {
    var id: String { get }
    var mediaDimensions: CGSize { get }
    var isFilePresentation: Bool { get }
}

extension AttachmentResponse: BubbleMediaAttachment {
    var isFilePresentation: Bool {
        isDocumentAttachment
    }
    var isDocumentAttachment: Bool {
        let mime = kind.lowercased()
        return !mime.hasPrefix("image/") && !mime.hasPrefix("video/")
    }
    var documentSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
    var mediaDimensions: CGSize {
        isFilePresentation
            ? CGSize(width: 284, height: 80)
            : .init(width: Int(width ?? 0), height: Int(height ?? 0))
    }
}

extension LocalOutgoingAttachment: BubbleMediaAttachment {
    var isFilePresentation: Bool { isFile }
    var mediaDimensions: CGSize {
        isFile ? CGSize(width: 284, height: 80) : .init(width: width, height: height)
    }
}

enum TimelineMediaAttachment: BubbleMediaAttachment {
    case local(LocalOutgoingAttachment)
    case server(AttachmentResponse)

    var id: String {
        switch self {
        case .local(let attachment): attachment.id
        case .server(let attachment): attachment.id
        }
    }

    var mediaDimensions: CGSize {
        switch self {
        case .local(let attachment): attachment.mediaDimensions
        case .server(let attachment): attachment.mediaDimensions
        }
    }

    var isVideo: Bool {
        switch self {
        case .local(let item): item.mimeType.lowercased().hasPrefix("video/")
        case .server(let item): item.kind.lowercased().hasPrefix("video/")
        }
    }

    var audioURL: URL? {
        switch self {
        case .local(let item) where item.mimeType.lowercased().hasPrefix("audio/"):
            return URL(fileURLWithPath: item.sourcePath)
        case .server(let item)
        where item.state == .available && item.kind.lowercased().hasPrefix("audio/"):
            guard let url = URL(string: item.url),
                ["https", "http"].contains(url.scheme?.lowercased() ?? "")
            else { return nil }
            return url
        default: return nil
        }
    }

    var fileSize: CGSize {
        CGSize(width: 284, height: audioURL == nil ? 80 : 64 + BubbleMediaLayout.controlHeight)
    }

    var isFilePresentation: Bool {
        switch self {
        case .local(let attachment): attachment.isFilePresentation
        case .server(let attachment): attachment.isFilePresentation
        }
    }
}

extension ConversationTimelineEntry {
    var mediaAttachments: [TimelineMediaAttachment] {
        if case .pending(let pending) = self, pending.forwardRequest == nil {
            return pending.attachments.map(TimelineMediaAttachment.local)
        }
        return (presentationMessage?.attachments ?? []).map(TimelineMediaAttachment.server)
    }
}

/// The last visible tile represents the rest of the album. An unavailable
/// thumbnail must not block access to the available items behind it.
struct TimelineAlbumOverflow {
    let label: String
    let open: (() -> Void)?

    init(
        attachments: [TimelineMediaAttachment], start: Int, binding: TimelineRowBinding,
        row: TimelineMessageRow
    ) {
        let enabled = !binding.context.isInteractionPreview && !binding.actions.isSelectingMessages
        let count = attachments.count - start
        if case .pending(let pending) = row.entry,
            pending.attachments.dropFirst(start).contains(where: { $0.failure != nil }),
            let failed = binding.actions.openFailedMessage
        {
            label = AppLanguage.localized("Upload failed")
            open = enabled ? { failed(pending.clientGeneratedID) } : nil
            return
        }
        label = "+\(count)"
        guard enabled, let show = binding.actions.openMedia,
            let index = attachments[start...].firstIndex(where: {
                if case .server(let item) = $0 { return item.state == .available }
                return true
            })
        else {
            open = nil
            return
        }
        open = {
            if let gallery = MessageImageGallery(entry: row.entry, attachmentIndex: index) {
                show(gallery)
            }
        }
    }
}

enum BubbleMediaLayout {
    struct Cell<Attachment: BubbleMediaAttachment>: Hashable {
        let attachment: Attachment
        let frame: CGRect
        let overflowCount: Int
    }

    struct Gallery<Attachment: BubbleMediaAttachment>: Hashable {
        let cells: [Cell<Attachment>]
        let size: CGSize
    }

    static let controlHeight: CGFloat = 44
    static let collapsedFileCount = 3
    static let albumLimit = 9

    static func fileFrames(
        _ attachments: [TimelineMediaAttachment], width: CGFloat,
        expanded: Bool?
    ) -> (frames: [CGRect], height: CGFloat) {
        let count =
            expanded == false ? min(attachments.count, collapsedFileCount) : attachments.count
        var y: CGFloat = 0
        let frames = attachments.prefix(count).map { attachment in
            let height = attachment.fileSize.height
            defer { y += height + gap }
            return CGRect(x: 0, y: y, width: width, height: height)
        }
        if expanded != nil && attachments.count > collapsedFileCount {
            y += controlHeight
        }
        return (frames, max(0, y - gap))
    }

    static func overflow(at index: Int, count: Int) -> Int {
        index == albumLimit - 1 && count > albumLimit ? count - index : 0
    }

    static func playFrame(in bounds: CGRect) -> CGRect {
        let size = min(48, min(bounds.width, bounds.height) * 0.45)
        return CGRect(
            x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
    }

    private static let gap: CGFloat = 2
    private static let partitions = [
        [[2], [1, 1]],
        [[3], [2, 1], [1, 2]],
        [[2, 2], [3, 1], [1, 3], [4]],
        [[2, 3], [3, 2], [1, 2, 2], [2, 2, 1], [1, 3, 1]],
        [[3, 3], [2, 2, 2], [4, 2], [2, 4], [2, 3, 1], [1, 3, 2]],
        [[2, 2, 3], [2, 3, 2], [3, 2, 2], [3, 4], [4, 3]],
        [[2, 3, 3], [3, 2, 3], [3, 3, 2], [4, 4], [2, 2, 2, 2]],
        [[3, 3, 3], [2, 3, 4], [4, 3, 2], [2, 2, 2, 3], [3, 2, 2, 2]],
    ]

    static func bounds(availableWidth: CGFloat, heightLimit: CGFloat? = nil) -> CGSize? {
        guard availableWidth.isFinite, availableWidth > 0 else { return nil }
        let width = min(420, availableWidth)
        let height = heightLimit ?? min(560, width * 4 / 3)
        guard width > 0, height > 0 else { return nil }
        return .init(width: width, height: height)
    }

    static func preferredSize(
        for attachments: [TimelineMediaAttachment], availableWidth: CGFloat, heightLimit: CGFloat?
    ) -> CGSize? {
        guard let first = attachments.first else { return nil }
        if attachments.count == 1 {
            return singleSize(for: first, availableWidth: availableWidth, heightLimit: heightLimit)
        }
        // Album cells need only be partitioned once, at the final caption-aware width.
        return bounds(availableWidth: availableWidth)
    }

    static func singleHeight(
        for item: TimelineMediaAttachment, preferred: CGSize, width: CGFloat,
        availableWidth: CGFloat, heightLimit: CGFloat?, overlayHeight: CGFloat?
    ) -> CGFloat {
        let dimensions = item.mediaDimensions
        let height: CGFloat
        if overlayHeight != nil, !item.isVideo, !item.isFilePresentation, dimensions.width > 0,
            dimensions.height > 0
        {
            let limit = heightLimit ?? min(420, availableWidth) * 4 / 3
            height = min(limit, width * dimensions.height / dimensions.width)
        } else {
            height = min(preferred.height, heightLimit ?? min(560, width * 4 / 3))
        }
        return max(height, overlayHeight.map { $0 + 16 } ?? 0)
    }

    static func singleSize<Attachment: BubbleMediaAttachment>(
        for attachment: Attachment, availableWidth: CGFloat, heightLimit: CGFloat? = nil
    ) -> CGSize? {
        guard let limits = bounds(availableWidth: availableWidth, heightLimit: heightLimit) else {
            return nil
        }
        var width = attachment.mediaDimensions.width
        var height = attachment.mediaDimensions.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            let side = min(limits.width, limits.height)
            return .init(width: side, height: side)
        }
        let ratio = width / height
        let minimumWidth = min(120, limits.width)
        let minimumHeight = min(80, limits.height)
        if width > limits.width {
            width = limits.width
            height = width / ratio
        }
        if height > limits.height {
            height = limits.height
            width = height * ratio
        }
        if width < minimumWidth {
            let scale = minimumWidth / width
            if height * scale <= limits.height {
                width = minimumWidth
                height *= scale
            }
        }
        if height < minimumHeight {
            let scale = minimumHeight / height
            if width * scale <= limits.width {
                height = minimumHeight
                width *= scale
            }
        }
        // Extreme aspect ratios retain a minimum-sized container; the image remains contained.
        return .init(
            width: min(limits.width, max(width, minimumWidth)),
            height: min(limits.height, max(height, minimumHeight))
        )
    }

    static func gallery<Attachment: BubbleMediaAttachment>(
        for attachments: [Attachment], availableWidth: CGFloat
    ) -> Gallery<Attachment>? {
        guard let limits = bounds(availableWidth: availableWidth) else { return nil }
        return gallery(for: attachments, resolvedWidth: limits.width)
    }

    /// Text may widen a gallery past its preferred 420-point media width.
    static func gallery<Attachment: BubbleMediaAttachment>(
        for attachments: [Attachment], resolvedWidth: CGFloat
    ) -> Gallery<Attachment>? {
        guard resolvedWidth.isFinite, resolvedWidth > 0, attachments.count > 1 else { return nil }
        if attachments.contains(where: \.isFilePresentation) {
            let width = min(resolvedWidth, 420)
            let cells = attachments.enumerated().map { index, attachment in
                Cell(
                    attachment: attachment,
                    frame: CGRect(x: 0, y: CGFloat(index) * 82, width: width, height: 80),
                    overflowCount: 0)
            }
            return Gallery(
                cells: cells, size: CGSize(width: width, height: CGFloat(cells.count) * 82 - 2))
        }
        let limits = CGSize(width: resolvedWidth, height: resolvedWidth * 4 / 3)
        let items = attachments.prefix(albumLimit)
        let ratios = items.map { attachment -> CGFloat in
            let dimensions = attachment.mediaDimensions
            guard dimensions.width.isFinite, dimensions.height.isFinite,
                dimensions.width > 0, dimensions.height > 0
            else { return 1 }
            return min(2.5, max(0.5, dimensions.width / dimensions.height))
        }
        if (3...4).contains(items.count), ratios[0] < 0.8, resolvedWidth > gap {
            // A leading portrait spans the rows of its neighbors. Solve for
            // the common height after subtracting both axes' fixed gutters.
            let inverseSum = ratios.dropFirst().reduce(CGFloat.zero) { $0 + 1 / $1 }
            let gutters = CGFloat(items.count - 2) * gap
            let height = (resolvedWidth - gap + gutters / inverseSum) / (ratios[0] + 1 / inverseSum)
            if height > gutters {
                let left = height * ratios[0]
                let right = resolvedWidth - gap - left
                var cells = [
                    Cell(
                        attachment: items[0],
                        frame: CGRect(
                            x: 0, y: 0,
                            width: left, height: height), overflowCount: 0)
                ]
                var top: CGFloat = 0
                for index in 1..<items.count {
                    let rowHeight = index == items.count - 1 ? height - top : right / ratios[index]
                    let frame = CGRect(x: left + gap, y: top, width: right, height: rowHeight)
                    cells.append(Cell(attachment: items[index], frame: frame, overflowCount: 0))
                    top += rowHeight + gap
                }
                return Gallery(cells: cells, size: CGSize(width: resolvedWidth, height: height))
            }
        }
        guard
            let (partition, rows) = bestRows(
                ratios: ratios, width: limits.width, height: limits.height)
        else { return nil }
        let interRowGaps = CGFloat(rows.count - 1) * gap
        let contentHeight = rows.reduce(0, +)
        // Row heights already use the width left after gutters. A second height-only
        // scale would crop every tile in a tall album or a caption-widened bubble.
        let totalHeight = contentHeight + interRowGaps
        var cells: [Cell<Attachment>] = []
        cells.reserveCapacity(items.count)
        var index = 0
        var y: CGFloat = 0
        for (rowIndex, count) in partition.enumerated() {
            let rowHeight = rows[rowIndex]
            let rowWidth = limits.width - CGFloat(count - 1) * gap
            let sum = ratios[index..<index + count].reduce(0, +)
            var x: CGFloat = 0
            for itemIndex in 0..<count {
                let isLast = itemIndex == count - 1
                let cellWidth =
                    isLast
                    ? limits.width - x
                    : min(rowWidth * ratios[index + itemIndex] / sum, limits.width - x)
                let item = index + itemIndex
                cells.append(
                    .init(
                        attachment: items[item],
                        frame: .init(x: x, y: y, width: cellWidth, height: rowHeight),
                        overflowCount: overflow(at: item, count: attachments.count)
                    ))
                x += cellWidth + gap
            }
            y += rowHeight + gap
            index += count
        }
        return .init(cells: cells, size: .init(width: limits.width, height: totalHeight))
    }

    private static func bestRows(ratios: [CGFloat], width: CGFloat, height: CGFloat) -> (
        partition: [Int], heights: [CGFloat]
    )? {
        guard (2...albumLimit).contains(ratios.count) else { return nil }
        if ratios.count == 2, ratios.allSatisfy({ $0 > 1.2 }), width > gap {
            return ([1, 1], ratios.map { width / $0 })
        }
        var best: (partition: [Int], heights: [CGFloat])?
        var bestScore = CGFloat.infinity
        for partition in partitions[ratios.count - 2] {
            // Exact gaps are retained; defer layouts that leave no positive cell space.
            guard height > CGFloat(partition.count - 1) * gap,
                partition.allSatisfy({ width > CGFloat($0 - 1) * gap })
            else { continue }
            let rows = rowHeights(partition, ratios: ratios, width: width)
            guard rows.allSatisfy({ $0 > 0 }) else { continue }
            let candidateScore = score(rows, width: width, height: height)
            if candidateScore < bestScore {
                bestScore = candidateScore
                best = (partition, rows)
            }
        }
        return best
    }

    private static func rowHeights(_ partition: [Int], ratios: [CGFloat], width: CGFloat)
        -> [CGFloat]
    {
        var offset = 0
        return partition.map { count in
            defer { offset += count }
            return (width - CGFloat(count - 1) * gap) / ratios[offset..<offset + count].reduce(0, +)
        }
    }

    private static func score(_ rows: [CGFloat], width: CGFloat, height: CGFloat) -> CGFloat {
        let total = rows.reduce(0, +) + CGFloat(rows.count - 1) * gap
        var result: CGFloat = total > 1.3 * height ? (total - height) * 10 : 0
        for row in rows {
            if row > 1.5 * width { result += row * 20 }
            if row < 0.15 * width { result += (0.15 * width - row) * 5 }
        }
        let average = rows.reduce(0, +) / CGFloat(rows.count)
        return result + rows.reduce(0) { $0 + abs($1 - average) }
    }
}
