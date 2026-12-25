#if os(iOS)
    import ChahuaAPI
    import ImageIO
    import UIKit
    import SwiftUI

    /// Native rows reserve the frame and must yield their reply swipe to the
    /// SwiftUI scrubber. A distinct host makes that touch boundary explicit.
    final class TimelineFileControlHost: UIView {
        private let hosted: UIView & UIContentView
        var rootView: TimelineFileControl {
            didSet {
                let content = rootView
                hosted.configuration = UIHostingConfiguration { content }.margins(.all, 0)
            }
        }

        init(rootView: TimelineFileControl) {
            self.rootView = rootView
            hosted = UIHostingConfiguration { rootView }.margins(.all, 0).makeContentView()
            super.init(frame: .zero)
            hosted.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hosted.frame = bounds
            addSubview(hosted)
        }

        required init?(coder: NSCoder) { nil }
    }

    /// UIKit composition is required to keep media under native row reuse and the
    /// timeline's measured geometry, without a SwiftUI host/AttributeGraph per row.
    /// Decoding and animation share the account cache and never resize the tiles.
    @MainActor
    final class TimelineMediaView: UIView {
        private var binding: TimelineRowBinding?
        private var tiles: [TimelineMediaTileView] = []
        var fileControls: [TimelineFileControlHost] = []
        private var itemFrames: [CGRect] = []
        private var visible = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { nil }

        override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
            didSet {
                for tile in tiles { tile.accessibilityCustomActions = accessibilityCustomActions }
            }
        }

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
            setNeedsLayout()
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

        func refreshViewportVisibility() {
            for tile in tiles where !tile.isHidden { tile.refreshViewportVisibility() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            for (index, frame) in itemFrames.enumerated() where index < tiles.count {
                tiles[index].frame = frame
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            for tile in tiles where !tile.isHidden { tile.setVisible(visible) }
        }

        private func tile(at index: Int) -> TimelineMediaTileView {
            while tiles.count <= index {
                let tile = TimelineMediaTileView(frame: .zero)
                tile.accessibilityCustomActions = accessibilityCustomActions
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
    private final class TimelineMediaTileView: UIControl {
        var onOpen: (() -> Void)? {
            didSet { updateTapMarker() }
        }

        private let surface = UIView(frame: .zero)
        private let imageView = TimelineImageView(frame: .zero)
        private var stickerView: StickerMediaSurfaceView?
        private let warningSymbol = UIImageView(frame: .zero)
        private let warningLabel = UILabel(frame: .zero)
        private let documentSizeLabel = UILabel(frame: .zero)
        private let playSymbol = UIImageView(image: UIImage(systemName: "play.fill"))
        private let playBackground = UIView(frame: .zero)
        private var overflowBlur: UIVisualEffectView?
        private var overflowAnimator: UIViewPropertyAnimator?
        private let overflowShade = UIView(frame: .zero)
        private let overflowLabel = UILabel(frame: .zero)
        private let tapMarker = MessageRowGestureMarker(frame: .zero)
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
                return stickerView.accessibilityElements ?? []
            }
            return imageView.isHidden ? [] : imageView.accessibilityElements ?? []
        }

        override var isAccessibilityElement: Bool {
            get { retryAccessibilityElements.isEmpty }
            set { super.isAccessibilityElement = newValue }
        }

        override var accessibilityElements: [Any]? {
            get {
                let retries = retryAccessibilityElements
                guard !retries.isEmpty else { return nil }
                let element = openAccessibilityElement
                element.accessibilityLabel = accessibilityLabel
                element.accessibilityValue = accessibilityValue
                element.accessibilityHint = accessibilityHint
                element.accessibilityTraits = accessibilityTraits
                element.accessibilityCustomActions = accessibilityCustomActions
                element.accessibilityFrameInContainerSpace = bounds
                return [element] + retries
            }
            set {}
        }

        private final class OpenAccessibilityElement: UIAccessibilityElement {
            private weak var tile: TimelineMediaTileView?

            init(tile: TimelineMediaTileView) {
                self.tile = tile
                super.init(accessibilityContainer: tile)
            }

            override func accessibilityActivate() -> Bool {
                tile?.accessibilityActivate() ?? false
            }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            isAccessibilityElement = true
            surface.clipsToBounds = true
            addSubview(surface)
            surface.addSubview(imageView)
            warningSymbol.contentMode = .scaleAspectFit
            surface.addSubview(warningSymbol)
            configureLabel(warningLabel)
            warningLabel.numberOfLines = 2
            surface.addSubview(warningLabel)
            configureLabel(documentSizeLabel)
            documentSizeLabel.numberOfLines = 1
            documentSizeLabel.lineBreakMode = .byTruncatingTail
            surface.addSubview(documentSizeLabel)
            playBackground.backgroundColor = .black.withAlphaComponent(0.5)
            surface.addSubview(playBackground)
            playSymbol.tintColor = .white
            playSymbol.contentMode = .scaleAspectFit
            surface.addSubview(playSymbol)
            overflowShade.backgroundColor = .black.withAlphaComponent(0.4)
            overflowShade.isUserInteractionEnabled = false
            addSubview(overflowShade)
            configureLabel(overflowLabel)
            overflowLabel.font = .systemFont(ofSize: 32, weight: .semibold)
            overflowLabel.textColor = .white
            overflowLabel.layer.shadowColor = UIColor.black.cgColor
            overflowLabel.layer.shadowOpacity = 0.5
            overflowLabel.layer.shadowRadius = 3
            overflowLabel.layer.shadowOffset = CGSize(width: 0, height: 1)
            addSubview(overflowLabel)
            tapMarker.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(tapMarker)
            addTarget(self, action: #selector(activate), for: .touchUpInside)
            for name in [
                UIApplication.didBecomeActiveNotification,
                UIApplication.willResignActiveNotification,
                UIApplication.didEnterBackgroundNotification, UIScene.didActivateNotification,
                UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification,
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(visibilityChanged), name: name, object: nil)
            }
            resetChrome()
        }

        required init?(coder: NSCoder) { nil }

        deinit {
            localWorker?.cancel()
            localCompletion?.cancel()
            NotificationCenter.default.removeObserver(self)
            MainActor.assumeIsolated { overflowAnimator?.stopAnimation(true) }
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
            let video = !asFile && attachment.kind.lowercased().hasPrefix("video/")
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
                    isVideoPoster: true)
                playBackground.isHidden = overflow > 0
                playSymbol.isHidden = overflow > 0
            } else if document {
                imageView.clear()
                imageView.isHidden = true
                surface.backgroundColor = .secondarySystemBackground
                showWarning(symbol: "doc", label: attachment.fileName, color: .label)
                warningLabel.numberOfLines = 1
                warningLabel.textAlignment = .left
                warningLabel.lineBreakMode = .byTruncatingMiddle
                documentSizeLabel.text = attachment.kind + " · " + attachment.documentSize
                documentSizeLabel.textAlignment = .left
                documentSizeLabel.font = .systemFont(ofSize: captionSize * 0.9)
                documentSizeLabel.textColor = .secondaryLabel
                documentSizeLabel.isHidden = false
            } else {
                imageView.configure(
                    url: URL(string: attachment.url), contentMode: gallery ? .fill : .fit,
                    animates: RemoteImageFormat.isAnimated(contentType: attachment.kind),
                    showsBlurredBackdrop: !gallery,
                    thumbnailPixelSize: pixelSize(displayScale), mediaContext: mediaContext)
            }
            isEnabled =
                canOpen && (document || video || attachment.kind.lowercased().hasPrefix("image/"))
            accessibilityTraits = isEnabled ? .button : .image
            accessibilityLabel =
                document
                ? attachment.fileName + ", " + (documentSizeLabel.text ?? "")
                : video
                    ? (isEnabled
                        ? AppLanguage.localized("Play video") : AppLanguage.localized("Video"))
                    : isEnabled
                        ? AppLanguage.localized("Open image") : AppLanguage.localized("Image")
            updateTapMarker()
            setNeedsLayout()
        }

        func configureOverflow(_ action: TimelineAlbumOverflow) {
            unavailable = false
            warningSymbol.isHidden = true
            warningLabel.isHidden = true
            documentSizeLabel.isHidden = true
            overflowLabel.text = action.label
            overflowLabel.adjustsFontSizeToFitWidth = true
            overflowLabel.minimumScaleFactor = 0.35
            isEnabled = action.open != nil
            accessibilityLabel = action.label
            accessibilityTraits = isEnabled ? .button : .image
        }

        private func configureUnavailable(_ attachment: AttachmentResponse) {
            unavailable = true
            imageView.isHidden = true
            surface.backgroundColor = .secondarySystemBackground
            let label = AppLanguage.localized("Attachment unavailable")
            showWarning(
                symbol: "nosign", label: document ? attachment.fileName : label,
                color: .secondaryLabel)
            if document {
                warningLabel.numberOfLines = 1
                warningLabel.textAlignment = .left
                warningLabel.lineBreakMode = .byTruncatingMiddle
                documentSizeLabel.text = label + " · " + attachment.documentSize
                documentSizeLabel.textAlignment = .left
                documentSizeLabel.font = .systemFont(ofSize: captionSize * 0.9)
                documentSizeLabel.textColor = .secondaryLabel
                documentSizeLabel.isHidden = false
            }
            isEnabled = false
            accessibilityTraits = .image
            accessibilityLabel =
                document
                ? attachment.fileName + ", " + label + ", " + attachment.documentSize : label
            updateTapMarker()
            setNeedsLayout()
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
                documentSizeLabel.text = state + " · " + attachment.mimeType
                accessibilityValue = state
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
            let video = attachment.mimeType.lowercased().hasPrefix("video/")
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
            let mimeType = attachment.mimeType.lowercased()
            isEnabled = canOpen && (video || mimeType.hasPrefix("image/"))
            accessibilityTraits = isEnabled ? .button : .image
            accessibilityLabel =
                video && isEnabled ? AppLanguage.localized("Play video") : attachment.fileName
            accessibilityValue = status ?? (video && isEnabled ? attachment.fileName : nil)
            if let status {
                documentSizeLabel.text = status
                documentSizeLabel.textAlignment = .center
                documentSizeLabel.textColor = .white
                documentSizeLabel.font = .systemFont(ofSize: captionSize)
                documentSizeLabel.backgroundColor = .black.withAlphaComponent(0.65)
                documentSizeLabel.isHidden = false
            }
            updateTapMarker()
            setNeedsLayout()
            refreshVisibility()
        }

        func configureSticker(
            _ sticker: MessageStickerResponse?, displayScale: CGFloat, captionSize: CGFloat,
            mediaContext: AppMediaContext?, canOpen: Bool
        ) {
            discardLocal()
            imageView.clear()
            gallery = false
            self.captionSize = captionSize
            resetChrome()
            configureSurface(gallery: false, video: false, overflow: 0)
            surface.backgroundColor = .clear
            layer.cornerRadius = 8
            imageView.isHidden = true
            if let sticker {
                let view: StickerMediaSurfaceView
                if let stickerView {
                    view = stickerView
                } else {
                    view = StickerMediaSurfaceView(frame: bounds)
                    view.isAccessibilityElement = false
                    surface.addSubview(view)
                    stickerView = view
                }
                view.isHidden = false
                view.onError = { [weak self] in self?.accessibilityValue = $0 }
                view.configure(
                    media: sticker.media, emoji: sticker.emoji, displayScale: displayScale,
                    mediaContext: mediaContext, insetsArtwork: false)
            } else {
                clearSticker()
                showWarning(
                    symbol: "photo.badge.exclamationmark",
                    label: AppLanguage.localized("Sticker data is missing."), color: .secondaryLabel
                )
            }
            isEnabled = canOpen && sticker != nil
            accessibilityTraits = isEnabled ? .button : .image
            accessibilityLabel =
                (sticker?.name).flatMap { $0.isEmpty ? nil : $0 }
                ?? (sticker?.emoji).flatMap { $0.isEmpty ? nil : $0 }
                ?? AppLanguage.localized("Sticker")
            accessibilityHint = isEnabled ? AppLanguage.localized("Opens sticker pack") : nil
            updateTapMarker()
            setNeedsLayout()
        }

        private func clearSticker() {
            stickerView?.clear()
            stickerView?.isHidden = true
            accessibilityHint = nil
            accessibilityValue = nil
        }

        func clear() {
            discardLocal()
            clearSticker()
            imageView.clear()
            requestedVisible = false
            active = false
            isEnabled = false
            onOpen = nil
            overflowCount = 0
            stopOverflowBlur()
            resetChrome()
            accessibilityLabel = nil
        }

        func setVisible(_ visible: Bool) {
            requestedVisible = visible
            refreshVisibility()
        }

        func refreshViewportVisibility() {
            guard active != (!unavailable && requestedVisible && timelineMediaIsVisible) else {
                return
            }
            refreshVisibility()
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard isUserInteractionEnabled, !isHidden, alpha > 0,
                self.point(inside: point, with: event)
            else { return nil }
            // Bypass decorative poster/overflow overlays only for a retry button;
            // successful media retains the existing tile/gesture-marker action.
            if let stickerView, !stickerView.isHidden,
                let target = stickerView.hitTest(convert(point, to: stickerView), with: event)
            {
                return target
            }
            if overflowCount == 0, !imageView.isHidden,
                let target = imageView.hitTest(convert(point, to: imageView), with: event)
            {
                return target
            }
            return isEnabled ? self : nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            refreshVisibility()
        }

        override var isHidden: Bool {
            didSet { refreshVisibility() }
        }

        @objc private func visibilityChanged(_ notification: Notification) {
            if let scene = notification.object as? UIScene, scene !== window?.windowScene { return }
            switch notification.name {
            case UIApplication.willResignActiveNotification,
                UIApplication.didEnterBackgroundNotification,
                UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification:
                active = false
                cancelLocal()
                imageView.setVisible(false)
                stickerView?.setVisible(false)
                stopOverflowBlur()
            default:
                refreshVisibility()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            surface.frame = bounds
            imageView.frame = bounds
            stickerView?.frame = bounds
            overflowBlur?.frame = bounds
            overflowShade.frame = bounds
            overflowLabel.frame = CGRect(x: 0, y: bounds.midY - 21, width: bounds.width, height: 42)
            tapMarker.frame = bounds
            if !playBackground.isHidden {
                let frame = BubbleMediaLayout.playFrame(in: bounds)
                playBackground.frame = frame
                playBackground.layer.cornerRadius = frame.width / 2
                playSymbol.frame = frame.insetBy(dx: frame.width / 4, dy: frame.height / 4)
            }
            let labelHeight = min(bounds.height, ceil(captionSize * 1.4) * 2)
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
                let lineHeight = ceil(captionSize * 1.4)
                warningLabel.frame = CGRect(
                    x: 52, y: bounds.midY - lineHeight,
                    width: max(0, bounds.width - 64), height: lineHeight)
                documentSizeLabel.frame = CGRect(
                    x: 52, y: bounds.midY,
                    width: max(0, bounds.width - 64), height: lineHeight)
            } else if !documentSizeLabel.isHidden {
                let height = ceil(captionSize * 1.5)
                documentSizeLabel.frame = CGRect(
                    x: 0, y: bounds.maxY - height, width: bounds.width, height: height)
            }
            refreshVisibility()
        }

        override func accessibilityActivate() -> Bool {
            guard !unavailable, isEnabled, onOpen != nil else { return false }
            activate()
            return true
        }

        @objc private func activate() {
            guard !unavailable, isEnabled else { return }
            onOpen?()
        }

        private func updateTapMarker() {
            if isEnabled, onOpen != nil {
                tapMarker.configure(.tap { [weak self] in self?.activate() })
            } else {
                tapMarker.stop()
            }
        }

        private func configureLabel(_ label: UILabel) {
            label.textAlignment = .center
            label.lineBreakMode = .byWordWrapping
            label.isAccessibilityElement = false
        }

        private func pixelSize(_ scale: CGFloat) -> CGSize {
            CGSize(width: ceil(bounds.width * scale), height: ceil(bounds.height * scale))
        }

        private func configureSurface(gallery: Bool, video: Bool, overflow: Int) {
            layer.cornerRadius = 0
            surface.backgroundColor =
                gallery && !video
                ? UIColor(red: 244 / 255, green: 244 / 255, blue: 245 / 255, alpha: 1) : .black
            overflowCount = overflow
            if overflow == 0 { stopOverflowBlur() }
            overflowShade.isHidden = overflow == 0
            overflowLabel.isHidden = overflow == 0
            overflowLabel.text = overflow > 0 ? "+\(overflow)" : nil
        }

        private func startOverflowBlurIfNeeded() {
            guard overflowCount > 0, overflowAnimator == nil else { return }
            let blur: UIVisualEffectView
            if let overflowBlur {
                blur = overflowBlur
            } else {
                blur = UIVisualEffectView(effect: nil)
                blur.isUserInteractionEnabled = false
                insertSubview(blur, aboveSubview: surface)
                overflowBlur = blur
            }
            blur.frame = bounds
            blur.isHidden = false
            // UIKit does not support AppKit's CALayer CIFilter composition. A paused
            // native blur transition keeps the overflow surface lightly blurred,
            // including animated frames, without copying/rasterizing it every tick.
            let animator = UIViewPropertyAnimator(duration: 1, curve: .linear) {
                blur.effect = UIBlurEffect(style: .regular)
            }
            animator.pausesOnCompletion = true
            animator.startAnimation()
            animator.pauseAnimation()
            animator.fractionComplete = 0.12
            overflowAnimator = animator
        }

        private func stopOverflowBlur() {
            overflowAnimator?.stopAnimation(true)
            overflowAnimator = nil
            overflowBlur?.effect = nil
            overflowBlur?.isHidden = true
        }

        private func resetChrome() {
            unavailable = false
            document = false
            accessibilityValue = nil
            documentSizeLabel.isHidden = true
            documentSizeLabel.backgroundColor = .clear
            documentSizeLabel.text = nil
            warningLabel.numberOfLines = 2
            warningLabel.textAlignment = .center
            warningLabel.lineBreakMode = .byWordWrapping
            imageView.isHidden = false
            warningSymbol.isHidden = true
            warningLabel.isHidden = true
            warningLabel.text = nil
            playSymbol.isHidden = true
            playBackground.isHidden = true
            overflowShade.isHidden = true
            overflowLabel.isHidden = true
        }

        private func showWarning(symbol: String, label: String, color: UIColor) {
            warningSymbol.image = UIImage(systemName: symbol)
            warningSymbol.tintColor = color
            warningSymbol.isHidden = false
            warningLabel.font = .systemFont(ofSize: captionSize)
            warningLabel.textColor = color
            warningLabel.text = label
            warningLabel.isHidden = false
        }

        private func refreshVisibility() {
            let visible = !unavailable && requestedVisible && timelineMediaIsVisible
            if active != visible {
                active = visible
                if !visible {
                    cancelLocal()
                    stopOverflowBlur()
                }
            }
            imageView.setVisible(visible)
            // The sticker surface observes its own viewport/window lifecycle. A
            // transient offscreen result here must not latch its requested visibility off.
            stickerView?.setVisible(!unavailable && requestedVisible)
            if visible {
                startLocalIfNeeded()
                startOverflowBlurIfNeeded()
            }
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
#endif
