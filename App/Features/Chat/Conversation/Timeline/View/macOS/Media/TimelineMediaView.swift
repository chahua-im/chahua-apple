#if os(macOS)
    import AppKit
    import ChahuaAPI
    import CoreImage
    import ImageIO
    import SwiftUI

    /// AppKit owns row geometry. Host only the interactive file controls, not the
    /// native document tiles, so seeking and disclosure share the iOS implementation.
    typealias TimelineFileControlHost = NSHostingView<TimelineFileControl>

    /// The layout engine supplies every tile rectangle. This native composition keeps
    /// media out of per-row SwiftUI hosting and shares the account's existing image cache.
    @MainActor
    final class TimelineMediaView: NSView {
        private var binding: TimelineRowBinding?
        private var tiles: [TimelineMediaTileView] = []
        var fileControls: [TimelineFileControlHost] = []
        private var itemFrames: [CGRect] = []
        private var visible = false

        override var isFlipped: Bool { true }
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }

        func bind(_ binding: TimelineRowBinding) {
            self.binding = binding
            guard case .message(let row) = binding.presentation.row,
                let mediaFrame = binding.layout.frames[.media],
                row.entry.remoteMessage?.isDeleted != true
            else {
                clearFileControls()
                clearTiles(after: 0)
                itemFrames = []
                return
            }
            if row.entry.messageType != .file { clearFileControls() }
            let environment = binding.presentation.environment
            if row.entry.messageType == .sticker {
                itemFrames = [CGRect(origin: .zero, size: mediaFrame.size)]
                let tile = tile(at: 0)
                tile.frame = itemFrames[0]
                tile.configureSticker(
                    row.entry.sticker, displayScale: environment.displayScale,
                    captionSize: environment.captionSize, mediaContext: binding.mediaContext,
                    canOpen: !binding.context.isInteractionPreview
                        && binding.actions.openSticker != nil)
                tile.onOpen = { [weak self] in self?.openSticker() }
                tile.setVisible(visible)
                clearTiles(after: 1)
            } else if row.entry.messageType == .text || row.entry.messageType == .file {
                let attachments = row.entry.mediaAttachments
                let progress = row.entry.outboxPhase?.preparationProgress ?? [:]
                let count = attachments.count
                itemFrames =
                    count == 1
                    ? [CGRect(origin: .zero, size: mediaFrame.size)]
                    : binding.layout.mediaFrames
                if row.entry.messageType == .file {
                    configureFileControls(
                        binding, row: row, attachments: attachments,
                        mediaFrame: mediaFrame, frames: &itemFrames)
                }
                for index in itemFrames.indices {
                    let tile = tile(at: index)
                    tile.frame = itemFrames[index]
                    let overflow =
                        row.entry.messageType == .file
                        ? 0
                        : BubbleMediaLayout.overflow(at: index, count: count)
                    switch attachments[index] {
                    case .local(let attachment):
                        tile.configurePending(
                            attachment, gallery: count > 1, overflow: overflow,
                            asFile: row.entry.messageType == .file,
                            progress: progress[attachment.id],
                            captionSize: environment.captionSize,
                            canOpen: !binding.context.isInteractionPreview
                                && (row.entry.messageType == .file
                                    ? binding.actions.openAttachment != nil
                                    : binding.actions.openMedia != nil)
                        )
                    case .server(let attachment):
                        tile.configureRemote(
                            attachment, gallery: count > 1, overflow: overflow,
                            asFile: row.entry.messageType == .file,
                            displayScale: environment.displayScale,
                            captionSize: environment.captionSize,
                            mediaContext: binding.mediaContext,
                            canOpen: !binding.context.isInteractionPreview
                                && (row.entry.messageType == .file
                                    || attachment.isDocumentAttachment
                                    ? binding.actions.openAttachment != nil
                                    : binding.actions.openMedia != nil)
                        )
                    }
                    if overflow > 0 {
                        let action = TimelineAlbumOverflow(
                            attachments: attachments, start: index, binding: binding, row: row)
                        tile.configureOverflow(action)
                        tile.onOpen = action.open
                    } else {
                        tile.onOpen = { [weak self] in self?.openAttachment(at: index) }
                    }
                    tile.setVisible(visible)
                }
                clearTiles(after: itemFrames.count)
            } else {
                itemFrames = []
                clearTiles(after: 0)
            }
            needsLayout = true
        }

        func clear() {
            binding = nil
            clearFileControls()
            visible = false
            itemFrames = []
            clearTiles(after: 0)
        }

        func setVisible(_ visible: Bool) {
            self.visible = visible
            for tile in tiles where !tile.isHidden { tile.setVisible(visible) }
        }

        override func layout() {
            super.layout()
            for (index, frame) in itemFrames.enumerated() where index < tiles.count {
                tiles[index].frame = frame
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for tile in tiles where !tile.isHidden { tile.setVisible(visible) }
        }

        private func tile(at index: Int) -> TimelineMediaTileView {
            while tiles.count <= index {
                let tile = TimelineMediaTileView(frame: .zero)
                tiles.append(tile)
                addSubview(tile)
            }
            let tile = tiles[index]
            tile.isHidden = false
            return tile
        }

        private func clearTiles(after count: Int) {
            for index in count..<tiles.count {
                tiles[index].clear()
                tiles[index].isHidden = true
            }
        }

        private func openAttachment(at index: Int) {
            guard let binding, !binding.context.isInteractionPreview,
                case .message(let row) = binding.presentation.row
            else { return }
            let attachments = row.entry.mediaAttachments
            guard attachments.indices.contains(index) else { return }
            if case .server(let attachment) = attachments[index], attachment.state == .unavailable {
                return
            }
            switch attachments[index] {
            case .local(let file) where row.entry.messageType == .file:
                binding.actions.openAttachment?(
                    AttachmentResponse(
                        id: file.id, url: URL(fileURLWithPath: file.sourcePath).absoluteString,
                        kind: file.mimeType, size: file.byteCount, fileName: file.fileName),
                    row.entry.presentationMessage?.id)
                return
            case .server(let attachment)
            where row.entry.messageType == .file || attachment.isDocumentAttachment:
                binding.actions.openAttachment?(attachment, row.entry.presentationMessage?.id)
                return
            default:
                break
            }
            if let gallery = MessageImageGallery(entry: row.entry, attachmentIndex: index) {
                binding.actions.openMedia?(gallery)
            }
        }

        private func openSticker() {
            guard let binding, !binding.context.isInteractionPreview,
                case .message(let row) = binding.presentation.row,
                row.entry.remoteMessage?.isDeleted != true, let sticker = row.entry.sticker
            else { return }
            binding.actions.openSticker?(sticker.id)
        }
    }

    @MainActor
    private final class TimelineMediaTileView: NSButton {
        var onOpen: (() -> Void)?

        private let surface = TimelineMediaSurface(frame: .zero)
        private let imageView = TimelineImageView(frame: .zero)
        private var stickerView: StickerMediaSurfaceView?
        private let warningSymbol = NSImageView(frame: .zero)
        private let warningLabel = NSTextField(wrappingLabelWithString: "")
        private let documentSizeLabel = NSTextField(labelWithString: "")
        private let playSymbol = NSImageView(frame: .zero)
        private let playBackground = NSView(frame: .zero)
        private let overflowShade = NSView(frame: .zero)
        private let overflowLabel = NSTextField(labelWithString: "")
        private var localPath: String?
        private var localAttachmentGeneration: String?
        private var localImage: CGImage?
        private var localFailed = false
        private var localWorker: Task<CGImage?, Never>?
        private var localCompletion: Task<Void, Never>?
        private var localGeneration: UInt64 = 0
        private var requestedVisible = false
        private var active = false
        private var gallery = false
        private var captionSize: CGFloat = 12
        private var overflowCount = 0
        private var document = false
        private var unavailable = false
        private lazy var openAccessibilityElement = OpenAccessibilityElement(tile: self)

        private var retryAccessibilityElements: [Any] {
            if let stickerView, !stickerView.isHidden {
                return stickerView.accessibilityChildren() ?? []
            }
            return imageView.isHidden ? [] : imageView.accessibilityChildren() ?? []
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            retryAccessibilityElements.isEmpty ? super.accessibilityRole() : .group
        }

        override func accessibilityChildren() -> [Any]? {
            let retries = retryAccessibilityElements
            guard !retries.isEmpty else { return super.accessibilityChildren() }
            let element = openAccessibilityElement
            element.setAccessibilityRole(isEnabled ? .button : .image)
            element.setAccessibilityLabel(accessibilityLabel())
            element.setAccessibilityValue(accessibilityValue())
            element.setAccessibilityHelp(accessibilityHelp())
            element.setAccessibilityFrame(
                window?.convertToScreen(convert(bounds, to: nil)) ?? .zero)
            return [element] + retries
        }

        private final class OpenAccessibilityElement: NSAccessibilityElement {
            private weak var tile: TimelineMediaTileView?

            init(tile: TimelineMediaTileView) {
                self.tile = tile
                super.init()
                setAccessibilityParent(tile)
            }

            override func accessibilityPerformPress() -> Bool {
                guard let tile, tile.isEnabled, tile.onOpen != nil else { return false }
                tile.activate()
                return true
            }
        }

        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            title = ""
            isBordered = false
            imagePosition = .noImage
            bezelStyle = .regularSquare
            focusRingType = .exterior
            target = self
            action = #selector(activate)
            wantsLayer = true
            layer?.masksToBounds = true
            surface.wantsLayer = true
            surface.layer?.masksToBounds = true
            addSubview(surface)
            surface.addSubview(imageView)
            warningSymbol.imageScaling = .scaleProportionallyUpOrDown
            surface.addSubview(warningSymbol)
            configureLabel(warningLabel)
            surface.addSubview(warningLabel)
            configureLabel(documentSizeLabel)
            documentSizeLabel.maximumNumberOfLines = 1
            surface.addSubview(documentSizeLabel)
            playBackground.wantsLayer = true
            playBackground.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
            surface.addSubview(playBackground)
            playSymbol.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
            playSymbol.contentTintColor = .white
            playSymbol.imageScaling = .scaleProportionallyUpOrDown
            surface.addSubview(playSymbol)
            overflowShade.wantsLayer = true
            overflowShade.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.4).cgColor
            addSubview(overflowShade)
            configureLabel(overflowLabel)
            overflowLabel.font = .systemFont(ofSize: 32, weight: .semibold)
            overflowLabel.textColor = .white
            overflowLabel.wantsLayer = true
            overflowLabel.layer?.shadowColor = NSColor.black.cgColor
            overflowLabel.layer?.shadowOpacity = 0.5
            overflowLabel.layer?.shadowRadius = 3
            overflowLabel.layer?.shadowOffset = CGSize(width: 0, height: 1)
            addSubview(overflowLabel)
            resetChrome()
        }

        required init?(coder: NSCoder) { nil }

        deinit {
            localWorker?.cancel()
            localCompletion?.cancel()
            NotificationCenter.default.removeObserver(self)
        }

        func configureRemote(
            _ attachment: AttachmentResponse, gallery: Bool, overflow: Int, asFile: Bool = false,
            displayScale: CGFloat,
            captionSize: CGFloat, mediaContext: AppMediaContext?, canOpen: Bool
        ) {
            let unavailable = attachment.state == .unavailable
            if unavailable { imageView.clear() }
            clearSticker()
            discardLocal()
            self.gallery = gallery
            self.captionSize = captionSize
            resetChrome()
            let kind = attachment.kind.lowercased()
            let video = !asFile && kind.hasPrefix("video/")
            configureSurface(gallery: gallery, video: video, overflow: overflow)
            document = asFile || attachment.isDocumentAttachment
            if unavailable {
                configureUnavailable(attachment)
                return
            }
            if video {
                imageView.configure(
                    url: URL(string: attachment.url), contentMode: gallery ? .fill : .fit,
                    animates: false, showsBlurredBackdrop: !gallery,
                    thumbnailPixelSize: VideoPoster.pixelSize, mediaContext: mediaContext,
                    sourceKind: .videoPoster)
                playBackground.isHidden = overflow > 0
                playSymbol.isHidden = overflow > 0
            } else if document {
                imageView.clear()
                imageView.isHidden = true
                surface.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
                showWarning(symbol: "doc", label: attachment.fileName, color: .labelColor)
                warningLabel.maximumNumberOfLines = 1
                warningLabel.alignment = .left
                warningLabel.lineBreakMode = .byTruncatingMiddle
                documentSizeLabel.stringValue = attachment.kind + " · " + attachment.documentSize
                documentSizeLabel.alignment = .left
                documentSizeLabel.font = .systemFont(ofSize: captionSize * 0.9)
                documentSizeLabel.textColor = .secondaryLabelColor
                documentSizeLabel.isHidden = false
            } else {
                imageView.configure(
                    url: URL(string: attachment.url), contentMode: gallery ? .fill : .fit,
                    animates: RemoteImageFormat.isAnimated(contentType: attachment.kind),
                    showsBlurredBackdrop: !gallery,
                    thumbnailPixelSize: pixelSize(displayScale), mediaContext: mediaContext)
            }
            isEnabled = canOpen && (document || video || kind.hasPrefix("image/"))
            setAccessibilityRole(isEnabled ? .button : .image)
            setAccessibilityLabel(
                document
                    ? attachment.fileName + ", " + documentSizeLabel.stringValue
                    : video
                        ? AppLanguage.localized("Play video")
                        : isEnabled
                            ? AppLanguage.localized("Open image") : AppLanguage.localized("Image"))
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }

        func configureOverflow(_ action: TimelineAlbumOverflow) {
            unavailable = false
            warningSymbol.isHidden = true
            warningLabel.isHidden = true
            documentSizeLabel.isHidden = true
            overflowLabel.stringValue = action.label
            overflowLabel.font = .systemFont(
                ofSize: min(32, bounds.width / CGFloat(max(2, action.label.count))),
                weight: .semibold)
            isEnabled = action.open != nil
            setAccessibilityLabel(action.label)
            setAccessibilityRole(isEnabled ? .button : .image)
        }

        private func configureUnavailable(_ attachment: AttachmentResponse) {
            unavailable = true
            imageView.isHidden = true
            surface.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            let label = AppLanguage.localized("Attachment unavailable")
            showWarning(
                symbol: "nosign", label: document ? attachment.fileName : label,
                color: .secondaryLabelColor)
            if document {
                warningLabel.maximumNumberOfLines = 1
                warningLabel.alignment = .left
                warningLabel.lineBreakMode = .byTruncatingMiddle
                documentSizeLabel.stringValue = label + " · " + attachment.documentSize
                documentSizeLabel.alignment = .left
                documentSizeLabel.font = .systemFont(ofSize: captionSize * 0.9)
                documentSizeLabel.textColor = .secondaryLabelColor
                documentSizeLabel.isHidden = false
            }
            isEnabled = false
            setAccessibilityRole(.image)
            setAccessibilityLabel(
                document
                    ? attachment.fileName + ", " + label + ", " + attachment.documentSize : label)
            needsLayout = true
            window?.invalidateCursorRects(for: self)
            refreshVisibility()
        }

        func configurePending(
            _ attachment: LocalOutgoingAttachment, gallery: Bool, overflow: Int,
            asFile: Bool = false, progress: Double?,
            captionSize: CGFloat, canOpen: Bool
        ) {
            let status = attachment.timelinePreparationStatus(progress: progress)
            if asFile || attachment.isFile {
                configureRemote(
                    AttachmentResponse(
                        id: attachment.id,
                        url: URL(fileURLWithPath: attachment.sourcePath).absoluteString,
                        kind: attachment.mimeType, size: attachment.byteCount,
                        fileName: attachment.fileName),
                    gallery: gallery, overflow: overflow, asFile: true, displayScale: 1,
                    captionSize: captionSize, mediaContext: nil, canOpen: canOpen)
                let state =
                    status
                    ?? AppLanguage.localized(attachment.isUploaded ? "Ready" : "Waiting to upload")
                documentSizeLabel.stringValue = state + " · " + attachment.mimeType
                setAccessibilityValue(state)
                return
            }
            clearSticker()
            let changed =
                localPath != attachment.previewPath
                || localAttachmentGeneration != attachment.generation
            let placementChanged = self.gallery != gallery
            self.gallery = gallery
            self.captionSize = captionSize
            resetChrome()
            let kind = attachment.mimeType.lowercased()
            let video = kind.hasPrefix("video/")
            configureSurface(gallery: gallery, video: video, overflow: overflow)
            if changed {
                discardLocal()
                localPath = attachment.previewPath
                localAttachmentGeneration = attachment.generation
                imageView.configureLocal(
                    image: nil, contentMode: gallery ? .fill : .fit, showsBlurredBackdrop: !gallery,
                    isLoading: true)
            } else if placementChanged {
                imageView.configureLocal(
                    image: localImage, contentMode: gallery ? .fill : .fit,
                    showsBlurredBackdrop: !gallery,
                    isLoading: localImage == nil && !localFailed)
            }
            playBackground.isHidden = !video || overflow > 0
            playSymbol.isHidden = !video || overflow > 0
            isEnabled = canOpen && (video || kind.hasPrefix("image/"))
            setAccessibilityRole(isEnabled ? .button : .image)
            setAccessibilityLabel(
                video && isEnabled ? AppLanguage.localized("Play video") : attachment.fileName)
            setAccessibilityValue(status)
            if let status {
                documentSizeLabel.stringValue = status
                documentSizeLabel.alignment = .center
                documentSizeLabel.textColor = .white
                documentSizeLabel.font = .systemFont(ofSize: captionSize)
                documentSizeLabel.drawsBackground = true
                documentSizeLabel.backgroundColor = .black.withAlphaComponent(0.65)
                documentSizeLabel.isHidden = false
            }
            needsLayout = true
            refreshVisibility()
        }

        func configureSticker(
            _ sticker: MessageStickerResponse?, displayScale: CGFloat, captionSize: CGFloat,
            mediaContext: AppMediaContext?, canOpen: Bool
        ) {
            discardLocal()
            imageView.clear()
            self.captionSize = captionSize
            resetChrome()
            configureSurface(gallery: false, video: false, overflow: 0)
            surface.layer?.backgroundColor = nil
            layer?.cornerRadius = 8
            imageView.isHidden = true
            if let sticker {
                let view: StickerMediaSurfaceView
                if let stickerView {
                    view = stickerView
                } else {
                    view = StickerMediaSurfaceView(frame: bounds)
                    view.setAccessibilityElement(false)
                    surface.addSubview(view)
                    stickerView = view
                }
                view.isHidden = false
                view.onError = { [weak self] in self?.setAccessibilityValue($0) }
                view.configure(
                    media: sticker.media, emoji: sticker.emoji, displayScale: displayScale,
                    mediaContext: mediaContext, insetsArtwork: false)
            } else {
                clearSticker()
                showWarning(
                    symbol: "photo.badge.exclamationmark",
                    label: AppLanguage.localized("Sticker data is missing."),
                    color: .secondaryLabelColor)
            }
            isEnabled = canOpen && sticker != nil
            setAccessibilityRole(isEnabled ? .button : .image)
            setAccessibilityLabel(
                (sticker?.name).flatMap { $0.isEmpty ? nil : $0 }
                    ?? (sticker?.emoji).flatMap { $0.isEmpty ? nil : $0 }
                    ?? AppLanguage.localized("Sticker"))
            setAccessibilityHelp(isEnabled ? AppLanguage.localized("Opens sticker pack") : nil)
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }

        private func clearSticker() {
            stickerView?.clear()
            stickerView?.isHidden = true
            setAccessibilityHelp(nil)
            setAccessibilityValue(nil)
        }

        func clear() {
            discardLocal()
            clearSticker()
            imageView.clear()
            requestedVisible = false
            active = false
            onOpen = nil
            isEnabled = false
            resetChrome()
            setAccessibilityLabel(nil)
        }

        func setVisible(_ visible: Bool) {
            requestedVisible = visible
            refreshVisibility()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard !isHidden, bounds.contains(convert(point, from: superview)) else { return nil }
            // The tile owns normal media taps, but recovery controls must receive
            // their own events even when opening the media is unavailable.
            if let stickerView, !stickerView.isHidden,
                let target = stickerView.hitTest(surface.convert(point, from: superview))
            {
                return target
            }
            if overflowCount == 0, !imageView.isHidden,
                let target = imageView.hitTest(surface.convert(point, from: superview))
            {
                return target
            }
            return isEnabled ? self : nil
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                for name in [
                    NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                    NSWindow.didChangeOcclusionStateNotification,
                ] {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(windowVisibilityChanged), name: name,
                        object: window)
                }
            }
            refreshVisibility()
        }

        override func viewDidHide() {
            super.viewDidHide()
            refreshVisibility()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            refreshVisibility()
        }

        @objc private func windowVisibilityChanged() { refreshVisibility() }

        override func layout() {
            super.layout()
            surface.frame = bounds
            imageView.frame = bounds
            stickerView?.frame = bounds
            overflowShade.frame = bounds
            overflowLabel.frame = CGRect(x: 0, y: bounds.midY - 21, width: bounds.width, height: 42)
            if !playBackground.isHidden {
                let frame = BubbleMediaLayout.playFrame(in: bounds)
                playBackground.frame = frame
                playBackground.layer?.cornerRadius = frame.width / 2
                playSymbol.frame = frame.insetBy(dx: frame.width / 4, dy: frame.height / 4)
            }
            let lineHeight = ceil(captionSize * 1.4)
            let labelHeight = min(bounds.height, lineHeight * 2)
            warningLabel.frame = CGRect(
                x: 8, y: bounds.midY + 5, width: max(0, bounds.width - 16), height: labelHeight)
            warningSymbol.frame = CGRect(
                x: bounds.midX - 12, y: bounds.midY - 27, width: 24, height: 24)
            if unavailable && !document {
                warningLabel.isHidden = bounds.width < 96 || bounds.height < 64
                if warningLabel.isHidden {
                    let size = min(24, bounds.width, bounds.height)
                    warningSymbol.frame = CGRect(
                        x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size,
                        height: size)
                }
            }
            if document {
                warningSymbol.frame = CGRect(x: 16, y: bounds.midY - 12, width: 24, height: 24)
                warningLabel.frame = CGRect(
                    x: 52, y: bounds.midY - lineHeight,
                    width: max(0, bounds.width - 64), height: lineHeight)
                documentSizeLabel.frame = CGRect(
                    x: 52, y: bounds.midY,
                    width: max(0, bounds.width - 64), height: lineHeight)
            } else if !documentSizeLabel.isHidden {
                documentSizeLabel.frame = CGRect(
                    x: 0, y: bounds.maxY - lineHeight, width: bounds.width, height: lineHeight)
            }
            refreshVisibility()
        }

        @objc private func activate() {
            guard !unavailable, isEnabled else { return }
            onOpen?()
        }

        private func configureLabel(_ label: NSTextField) {
            label.isEditable = false
            label.isSelectable = false
            label.isBordered = false
            label.drawsBackground = false
            label.alignment = .center
            label.cell?.lineBreakMode = .byWordWrapping
            label.setAccessibilityElement(false)
        }

        private func pixelSize(_ scale: CGFloat) -> CGSize {
            CGSize(width: ceil(bounds.width * scale), height: ceil(bounds.height * scale))
        }

        private func configureSurface(gallery: Bool, video: Bool, overflow: Int) {
            layer?.cornerRadius = 0
            surface.layer?.backgroundColor =
                gallery && !video
                ? NSColor(srgbRed: 244.0 / 255, green: 244.0 / 255, blue: 245.0 / 255, alpha: 1)
                    .cgColor
                : NSColor.black.cgColor
            if (overflowCount > 0) != (overflow > 0) {
                surface.layer?.filters =
                    overflow > 0
                    ? [CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 2])]
                        .compactMap { $0 }
                    : nil
            }
            overflowCount = overflow
            overflowShade.isHidden = overflow == 0
            overflowLabel.isHidden = overflow == 0
            overflowLabel.stringValue = overflow > 0 ? "+\(overflow)" : ""
        }

        private func resetChrome() {
            unavailable = false
            document = false
            setAccessibilityValue(nil)
            documentSizeLabel.isHidden = true
            documentSizeLabel.drawsBackground = false
            documentSizeLabel.stringValue = ""
            warningLabel.maximumNumberOfLines = 2
            warningLabel.alignment = .center
            warningLabel.lineBreakMode = .byWordWrapping
            imageView.isHidden = false
            warningSymbol.isHidden = true
            warningLabel.isHidden = true
            warningLabel.stringValue = ""
            playSymbol.isHidden = true
            playBackground.isHidden = true
            overflowShade.isHidden = true
            overflowLabel.isHidden = true
        }

        private func showWarning(symbol: String, label: String, color: NSColor) {
            warningSymbol.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            warningSymbol.contentTintColor = color
            warningSymbol.isHidden = false
            warningLabel.font = .systemFont(ofSize: captionSize)
            warningLabel.textColor = color
            warningLabel.stringValue = label
            warningLabel.isHidden = false
        }

        private func refreshVisibility() {
            let visible =
                !unavailable && requestedVisible && window != nil && !isHiddenOrHasHiddenAncestor
                && !visibleRect.isEmpty && window?.isVisible == true
                && window?.isMiniaturized == false
            if active != visible {
                active = visible
                if !visible { cancelLocal() }
            }
            imageView.setVisible(visible)
            // The sticker surface observes its own viewport/window lifecycle. A
            // transient offscreen result here must not latch its requested visibility off.
            stickerView?.setVisible(!unavailable && requestedVisible)
            if visible { startLocalIfNeeded() }
        }

        private func startLocalIfNeeded() {
            guard !unavailable, active, let path = localPath, localImage == nil, !localFailed,
                localWorker == nil
            else { return }
            let current = localGeneration
            let worker = Task.detached(priority: .utility) { () -> CGImage? in
                guard !Task.isCancelled,
                    let source = CGImageSourceCreateWithURL(
                        URL(fileURLWithPath: path) as CFURL, nil)
                else { return nil }
                let image = CGImageSourceCreateThumbnailAtIndex(
                    source, 0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: 640,
                    ] as CFDictionary)
                return Task.isCancelled ? nil : image
            }
            localWorker = worker
            localCompletion = Task { [weak self] in
                let image = await worker.value
                guard !Task.isCancelled, let self, self.localGeneration == current,
                    self.localPath == path, !self.unavailable, self.active
                else { return }
                self.localWorker = nil
                self.localCompletion = nil
                self.localImage = image
                self.localFailed = image == nil
                self.imageView.configureLocal(
                    image: image, contentMode: self.gallery ? .fill : .fit,
                    showsBlurredBackdrop: !self.gallery, isLoading: false)
                self.imageView.setVisible(self.active)
            }
        }

        private func cancelLocal() {
            localGeneration &+= 1
            localWorker?.cancel()
            localWorker = nil
            localCompletion?.cancel()
            localCompletion = nil
        }

        private func discardLocal() {
            cancelLocal()
            localPath = nil
            localAttachmentGeneration = nil
            localImage = nil
            localFailed = false
        }
    }

    @MainActor
    private final class TimelineMediaSurface: NSView {
        override var isFlipped: Bool { true }
    }
#endif
