#if os(iOS)
    import ChahuaAPI
    import ImageIO
    import SwiftUI
    import UIKit
    import UniformTypeIdentifiers

    @MainActor
    enum ConversationScreenshotRenderer {
        static let width: CGFloat = 390
        static let scale: CGFloat = 2
        static let maximumPixelHeight = 16_384
        static let maximumBitmapBytes = 64 * 1_024 * 1_024
        private static let bottomInset: CGFloat = 8

        struct Plan {
            let environment: TimelineLayoutEnvironment
            let rows: [PreparedRow]
            let headerHeight: CGFloat
            let gapsBeforeRows: [Int: GapLayout]
            let pixelSize: CGSize
        }

        struct GapLayout {
            let text: String
            let labelSize: CGSize
            let height: CGFloat
        }

        /// Measurement is deliberately separate from view/media creation. An oversized
        /// selection fails before allocating the bitmap or starting any media requests.
        static func makePlan(_ request: ConversationScreenshotRequest) throws -> Plan {
            guard !request.messages.isEmpty else {
                throw ConversationScreenshotError.emptySelection
            }
            let direction: LayoutDirection =
                request.locale.language.characterDirection == .rightToLeft
                ? .rightToLeft : .leftToRight
            let environment = TimelineLayoutEnvironment.current(
                timelineWidth: width, displayScale: scale, bodySize: 17, captionSize: 12,
                caption2Size: 11, avatarSize: 36, locale: request.locale,
                timeZone: request.timeZone, layoutDirection: direction, language: request.language,
                showAllAvatars: request.showAllAvatars,
                showsMessageDetails: request.showsMessageDetails, isWideChatLayout: false)
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = request.locale
            calendar.timeZone = request.timeZone
            let messages = request.messages.sorted { $0.id < $1.id }
            let gaps = request.gapsBeforeMessages.filter { element in
                guard element.key != messages.first?.id else { return false }
                if case .known(let count) = element.value { return count > 0 }
                return true
            }
            let rows = TimelineRowsBuilder(
                currentUserID: request.currentUserID, calendar: calendar,
                groupBreakBeforeMessageIDs: Set(gaps.keys)
            ).build(messages)
            var gapsBeforeRows: [Int: GapLayout] = [:]
            for (index, row) in rows.enumerated() {
                guard let id = row.messageID, let gap = gaps[id] else { continue }
                var insertionIndex = index
                if index > 0, case .dateSeparator = rows[index - 1] {
                    insertionIndex -= 1
                }
                gapsBeforeRows[insertionIndex] = ConversationScreenshotGapView.layout(
                    text: gap.label(for: request))
            }
            let cache = TimelineRowCache(
                currentUserID: request.currentUserID, isThreadTimeline: request.threadID != nil)
            let headerHeight = ConversationScreenshotHeaderView.height(for: request)
            var totalHeight = headerHeight + bottomInset
            try validateHeight(totalHeight)
            var preparedRows: [PreparedRow] = []
            preparedRows.reserveCapacity(rows.count)
            for (index, row) in rows.enumerated() {
                try Task.checkCancellation()
                totalHeight += gapsBeforeRows[index]?.height ?? 0
                try validateHeight(totalHeight)
                let exportRow: TimelineRow
                if case .message(var message) = row {
                    message.isRead =
                        message.isOutgoing
                        && message.entry.serverID.map(request.readMessageIDs.contains) == true
                    if let remote = message.entry.remoteMessage {
                        try validateRequiredMedia(remote)
                    }
                    exportRow = .message(message)
                } else {
                    exportRow = row
                }
                let prepared = cache.prepared(exportRow, environment: environment)
                totalHeight += rowHeight(prepared)
                try validateHeight(totalHeight)
                preparedRows.append(prepared)
            }
            return Plan(
                environment: environment, rows: preparedRows, headerHeight: headerHeight,
                gapsBeforeRows: gapsBeforeRows,
                pixelSize: CGSize(width: width * scale, height: ceil(totalHeight * scale)))
        }

        static func render(
            _ request: ConversationScreenshotRequest, mediaContext: AppMediaContext?,
            mediaPresentation: UIView? = nil
        ) async throws -> ConversationScreenshotResult {
            try Task.checkCancellation()
            let plan = try makePlan(request)
            let pixelWidth = Int(plan.pixelSize.width)
            let pixelHeight = Int(plan.pixelSize.height)
            guard
                let bitmap = CGContext(
                    data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                    bytesPerRow: pixelWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw ConversationScreenshotError.renderingFailed }
            bitmap.translateBy(x: 0, y: CGFloat(pixelHeight))
            bitmap.scaleBy(x: scale, y: -scale)
            let background = backgroundColor(isDark: request.isDark)
            bitmap.setFillColor(background.cgColor)
            bitmap.fill(
                CGRect(
                    origin: .zero, size: CGSize(width: width, height: CGFloat(pixelHeight) / scale))
            )

            // A detached controller supplies traits only. It never creates, borrows,
            // presents in, or becomes a key window, and visibility stays truthful.
            let host = UIViewController()
            host.loadViewIfNeeded()
            host.overrideUserInterfaceStyle = request.isDark ? .dark : .light
            host.view.traitOverrides.preferredContentSizeCategory = .large
            host.view.traitOverrides.displayScale = scale
            host.view.traitOverrides.horizontalSizeClass = .compact
            host.view.traitOverrides.verticalSizeClass = .regular
            host.view.semanticContentAttribute =
                plan.environment.layoutDirection == .rightToLeft
                ? .forceRightToLeft : .forceLeftToRight
            host.view.backgroundColor = background
            host.view.isUserInteractionEnabled = false
            let traits = host.view.traitCollection
            let header = ConversationScreenshotHeaderView(
                request: request, mediaContext: mediaContext)
            let rowView = TimelineRowView(frame: .zero)
            let gapView =
                plan.gapsBeforeRows.isEmpty
                ? nil : ConversationScreenshotGapView(isDark: request.isDark)
            host.view.addSubview(header)
            host.view.addSubview(rowView)
            if let gapView { host.view.addSubview(gapView) }
            defer {
                header.clear()
                rowView.clear()
                header.removeFromSuperview()
                rowView.removeFromSuperview()
                gapView?.removeFromSuperview()
            }

            header.frame = CGRect(x: 0, y: 0, width: width, height: plan.headerHeight)
            host.view.frame = header.frame
            layoutTree(header)
            try await prepareMedia(in: header, presentation: mediaPresentation)
            try Task.checkCancellation()
            paint(header, into: bitmap, at: 0, traits: traits)
            header.clear()
            header.removeFromSuperview()

            var offset = plan.headerHeight
            for (index, prepared) in plan.rows.enumerated() {
                try Task.checkCancellation()
                if let gap = plan.gapsBeforeRows[index], let gapView {
                    host.view.frame = CGRect(x: 0, y: 0, width: width, height: gap.height)
                    gapView.frame = host.view.bounds
                    gapView.configure(gap)
                    layoutTree(gapView)
                    paint(gapView, into: bitmap, at: offset, traits: traits)
                    offset += gap.height
                }
                let height = rowHeight(prepared)
                host.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
                rowView.frame = host.view.bounds
                traits.performAsCurrent {
                    rowView.bind(
                        TimelineRowBinding(
                            presentation: prepared.presentation, layout: prepared.layout,
                            context: TimelineRowContext(
                                currentUserID: request.currentUserID,
                                isThreadTimeline: request.threadID != nil, isScreenshot: true),
                            actions: TimelineBubbleActions(), mediaContext: mediaContext))
                    layoutTree(rowView)
                }
                try await prepareMedia(in: rowView, presentation: mediaPresentation)
                try Task.checkCancellation()
                autoreleasepool {
                    paint(rowView, into: bitmap, at: offset, traits: traits)
                    rowView.clear()
                }
                offset += height
                await Task.yield()
            }
            try Task.checkCancellation()
            guard let image = bitmap.makeImage() else {
                throw ConversationScreenshotError.renderingFailed
            }
            let pixelSize = plan.pixelSize
            let encoding = Task.detached(priority: .userInitiated) {
                try save(image, pixelSize: pixelSize)
            }
            return try await withTaskCancellationHandler {
                let result = try await encoding.value
                do {
                    try Task.checkCancellation()
                    return result
                } catch {
                    result.removeTemporaryFile()
                    throw error
                }
            } onCancel: {
                encoding.cancel()
            }
        }

        private static func validateRequiredMedia(_ message: MessageResponse) throws {
            guard !message.isDeleted else { return }
            if message.messageType == .sticker {
                guard let media = message.sticker?.media, isValidMediaURL(media.url) else {
                    throw ConversationScreenshotError.renderingFailed
                }
            } else if message.messageType == .text {
                for attachment in message.attachments
                where attachment.state == .available && !attachment.isDocumentAttachment {
                    guard isValidMediaURL(attachment.url) else {
                        throw ConversationScreenshotError.renderingFailed
                    }
                }
            }
        }

        private static func isValidMediaURL(_ value: String) -> Bool {
            guard let url = URL(string: value) else { return false }
            if url.isFileURL { return !url.path.isEmpty }
            return (url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http")
                && url.host?.isEmpty == false
        }

        private static func rowHeight(_ row: PreparedRow) -> CGFloat {
            ceil(row.layout.size.height * scale) / scale
        }

        private static func validateHeight(_ height: CGFloat) throws {
            let pixels = ceil(height * scale)
            guard pixels.isFinite, pixels > 0, pixels <= CGFloat(maximumPixelHeight),
                pixels * width * scale * 4 <= CGFloat(maximumBitmapBytes)
            else { throw ConversationScreenshotError.oversized }
        }

        static func backgroundColor(isDark: Bool) -> UIColor {
            UIColor(ChahuaTheme.conversationBackground(for: isDark ? .dark : .light))
        }

        private static func layoutTree(_ view: UIView) {
            guard !view.isHidden else { return }
            view.contentScaleFactor = scale
            view.layoutIfNeeded()
            for child in view.subviews { layoutTree(child) }
        }

        private static func prepareMedia(in view: UIView, presentation: UIView?) async throws {
            try Task.checkCancellation()
            guard !view.isHidden, view.alpha > 0 else { return }
            if let sticker = view as? StickerMediaSurfaceView {
                // Sticker surfaces own their internal image/animation lifecycle.
                try await sticker.prepareForScreenshot(presentation: presentation)
                return
            }
            if let image = view as? TimelineImageView {
                try await image.prepareForScreenshot()
                return
            }
            for child in view.subviews {
                try await prepareMedia(in: child, presentation: presentation)
            }
        }

        private static func displayTree(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0 else { return }
            view.layer.displayIfNeeded()
            for child in view.subviews { displayTree(child) }
        }

        private static func paint(
            _ view: UIView, into bitmap: CGContext, at offset: CGFloat, traits: UITraitCollection
        ) {
            traits.performAsCurrent {
                displayTree(view)
                bitmap.saveGState()
                bitmap.translateBy(x: 0, y: offset)
                UIGraphicsPushContext(bitmap)
                view.layer.render(in: bitmap)
                UIGraphicsPopContext()
                bitmap.restoreGState()
            }
        }

        nonisolated private static func save(_ image: CGImage, pixelSize: CGSize) throws
            -> ConversationScreenshotResult
        {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConversationScreenshot-\(UUID().uuidString)", isDirectory: true)
            var saved = false
            defer {
                if !saved { try? FileManager.default.removeItem(at: directory) }
            }
            do {
                try Task.checkCancellation()
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                let fileURL = directory.appendingPathComponent("Conversation.png")
                guard
                    let destination = CGImageDestinationCreateWithURL(
                        fileURL as CFURL, UTType.png.identifier as CFString, 1, nil)
                else { throw ConversationScreenshotError.savingFailed }
                CGImageDestinationAddImage(destination, image, nil)
                try Task.checkCancellation()
                guard CGImageDestinationFinalize(destination) else {
                    throw ConversationScreenshotError.savingFailed
                }
                try Task.checkCancellation()
                saved = true
                return ConversationScreenshotResult(fileURL: fileURL, pixelSize: pixelSize)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ConversationScreenshotError.savingFailed
            }
        }
    }

    /// Export-only separators leave the live timeline's rows and styling untouched.
    @MainActor
    private final class ConversationScreenshotGapView: UIView {
        private static let font = UIFont.systemFont(ofSize: 13)
        private static let inset: CGFloat = 16
        private static let labelGap: CGFloat = 8
        private static let minimumRuleWidth: CGFloat = 24
        private let label = UILabel(frame: .zero)
        private let leadingRule = CAShapeLayer()
        private let trailingRule = CAShapeLayer()
        private var labelSize = CGSize.zero

        static func layout(text: String) -> ConversationScreenshotRenderer.GapLayout {
            let maximumLabelWidth =
                ConversationScreenshotRenderer.width - 2 * (inset + labelGap + minimumRuleWidth)
            let measured = (text as NSString).boundingRect(
                with: CGSize(width: maximumLabelWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font], context: nil)
            let size = CGSize(
                width: min(maximumLabelWidth, ceil(measured.width * 2) / 2),
                height: ceil(max(font.lineHeight, measured.height) * 2) / 2)
            return .init(text: text, labelSize: size, height: size.height + 16)
        }

        init(isDark: Bool) {
            super.init(frame: .zero)
            backgroundColor = ConversationScreenshotRenderer.backgroundColor(isDark: isDark)
            isUserInteractionEnabled = false
            let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
            label.font = Self.font
            label.textColor = UIColor.secondaryLabel.resolvedColor(with: traits)
            label.textAlignment = .center
            label.numberOfLines = 0
            addSubview(label)
            for rule in [leadingRule, trailingRule] {
                rule.strokeColor = UIColor.separator.resolvedColor(with: traits).cgColor
                rule.fillColor = nil
                rule.lineWidth = 0.5
                rule.lineDashPattern = [3, 2]
                layer.addSublayer(rule)
            }
        }

        required init?(coder: NSCoder) { nil }

        func configure(_ layout: ConversationScreenshotRenderer.GapLayout) {
            label.text = layout.text
            labelSize = layout.labelSize
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            label.frame = CGRect(
                x: (bounds.width - labelSize.width) / 2,
                y: (bounds.height - labelSize.height) / 2,
                width: labelSize.width, height: labelSize.height)
            leadingRule.frame = bounds
            trailingRule.frame = bounds
            let y = floor(bounds.midY * 2) / 2 + 0.25
            let leading = UIBezierPath()
            leading.move(to: CGPoint(x: Self.inset, y: y))
            leading.addLine(to: CGPoint(x: label.frame.minX - Self.labelGap, y: y))
            leadingRule.path = leading.cgPath
            let trailing = UIBezierPath()
            trailing.move(to: CGPoint(x: label.frame.maxX + Self.labelGap, y: y))
            trailing.addLine(to: CGPoint(x: bounds.width - Self.inset, y: y))
            trailingRule.path = trailing.cgPath
        }
    }
#endif
