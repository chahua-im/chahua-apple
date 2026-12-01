import ChahuaAPI
import Combine
import Kingfisher
import SwiftUI
import WebKit

#if os(iOS)
    import UIKit
    typealias StickerNativeView = UIView
    typealias StickerNativeImage = UIImage
#else
    import AppKit
    typealias StickerNativeView = NSView
    typealias StickerNativeImage = NSImage
#endif

struct StickerMediaView: View {
    let media: MessageStickerMediaResponse
    let emoji: String
    var insetsArtwork = true
    @Environment(\.mediaContext) private var mediaContext
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false

    var body: some View {
        StickerMediaRepresentable(
            media: media, emoji: emoji, mediaContext: mediaContext,
            displayScale: displayScale, visible: visible && scenePhase == .active,
            insetsArtwork: insetsArtwork
        )
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}

#if os(iOS)
    private struct StickerMediaRepresentable: UIViewRepresentable {
        let media: MessageStickerMediaResponse
        let emoji: String
        let mediaContext: AppMediaContext?
        let displayScale: CGFloat
        let visible: Bool
        let insetsArtwork: Bool

        func makeUIView(context: Context) -> StickerMediaSurfaceView {
            StickerMediaSurfaceView(frame: .zero)
        }
        func updateUIView(_ view: StickerMediaSurfaceView, context: Context) {
            view.configure(
                media: media, emoji: emoji, displayScale: displayScale, mediaContext: mediaContext,
                insetsArtwork: insetsArtwork)
            view.setVisible(visible)
        }
        static func dismantleUIView(_ view: StickerMediaSurfaceView, coordinator: ()) {
            view.clear()
        }
    }
#else
    private struct StickerMediaRepresentable: NSViewRepresentable {
        let media: MessageStickerMediaResponse
        let emoji: String
        let mediaContext: AppMediaContext?
        let displayScale: CGFloat
        let visible: Bool
        let insetsArtwork: Bool

        func makeNSView(context: Context) -> StickerMediaSurfaceView {
            StickerMediaSurfaceView(frame: .zero)
        }
        func updateNSView(_ view: StickerMediaSurfaceView, context: Context) {
            view.configure(
                media: media, emoji: emoji, displayScale: displayScale, mediaContext: mediaContext,
                insetsArtwork: insetsArtwork)
            view.setVisible(visible)
        }
        static func dismantleNSView(_ view: StickerMediaSurfaceView, coordinator: ()) {
            view.clear()
        }
    }
#endif

/// Shared native pixels keep measured timeline rows out of SwiftUI hosting while
/// giving picker/sheet previews the same account cache, animation and lifecycle.
@MainActor
final class StickerMediaSurfaceView: StickerNativeView {
    private let imageView = TimelineImageView(frame: .zero)
    #if os(iOS)
        private let statusLabel = UILabel(frame: .zero)
        private let progress = UIActivityIndicatorView(style: .medium)
        private let retryButton = UIButton(type: .system)
        private weak var observedScrollView: UIScrollView?
        private var scrollObservation: NSKeyValueObservation?
        private var screenshotMode = false {
            didSet {
                if !screenshotMode { screenshotReadiness?.fail(CancellationError()) }
            }
        }
        private var screenshotVideo: StickerVideoScreenshot?
        private var screenshotReadiness: ScreenshotMediaReadiness?
    #else
        private let statusLabel = NSTextField(wrappingLabelWithString: "")
        private let progress = NSProgressIndicator(frame: .zero)
        private let retryButton = NSButton(title: "", target: nil, action: nil)
        private weak var observedClipView: NSClipView?
        override var isFlipped: Bool { true }
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
    #endif
    private var video: StickerVideoPlayback?
    private var media: MessageStickerMediaResponse?
    private var mediaContext: AppMediaContext?
    private var loadPolicy = MediaLoadPolicy.cacheOnly
    private var userInitiated = false
    private var policyObservation: AnyCancellable?
    private var videoPosterRequested = false
    private var videoPosterResolved = false
    private var mediaGeneration: UInt64 = 0
    private var emoji = ""
    private var displayScale: CGFloat = 1
    private var imagePixels = CGSize.zero
    private var insetsArtwork = true
    private var requestedVisible = false
    private var isVideo = false
    private var failure: String?
    private var videoLoading = false
    private var hasVideoPoster = false
    var onError: ((String?) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(iOS)
            isUserInteractionEnabled = true
            accessibilityTraits = .image
            clipsToBounds = true
            statusLabel.font = .preferredFont(forTextStyle: .caption2)
            statusLabel.textColor = .secondaryLabel
            statusLabel.numberOfLines = 3
            statusLabel.isAccessibilityElement = false
            statusLabel.textAlignment = .center
            progress.hidesWhenStopped = true
            retryButton.setTitle(AppLanguage.localized("Retry"), for: .normal)
            retryButton.accessibilityLabel = AppLanguage.localized("Retry")
            retryButton.addTarget(self, action: #selector(retryMedia), for: .touchUpInside)
            for name in [
                UIApplication.didBecomeActiveNotification,
                UIApplication.willResignActiveNotification,
                UIScene.didActivateNotification, UIScene.willDeactivateNotification,
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(visibilityChanged), name: name, object: nil)
            }
        #else
            wantsLayer = true
            layer?.masksToBounds = true
            setAccessibilityElement(true)
            setAccessibilityRole(.image)
            statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.maximumNumberOfLines = 3
            statusLabel.setAccessibilityElement(false)
            statusLabel.alignment = .center
            progress.style = .spinning
            progress.controlSize = .small
            progress.isDisplayedWhenStopped = false
            retryButton.title = AppLanguage.localized("Retry")
            retryButton.setAccessibilityLabel(AppLanguage.localized("Retry"))
            retryButton.bezelStyle = .rounded
            retryButton.target = self
            retryButton.action = #selector(retryMedia)
            for name in [
                NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                NSWindow.didChangeOcclusionStateNotification,
                NSApplication.didBecomeActiveNotification,
                NSApplication.didResignActiveNotification,
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(visibilityChanged), name: name, object: nil)
            }
        #endif
        addSubview(imageView)
        addSubview(statusLabel)
        addSubview(progress)
        // Retry stays native: measured timeline rows must not host a SwiftUI tree
        // just for recovery controls. Only the controls intercept sticker hits.
        addSubview(retryButton)
        retryButton.isHidden = true
        statusLabel.isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
        MainActor.assumeIsolated { video?.stop() }
    }

    func configure(
        media: MessageStickerMediaResponse, emoji: String, displayScale: CGFloat,
        mediaContext: AppMediaContext?, insetsArtwork: Bool = true
    ) {
        let changed = self.media != media || self.mediaContext !== mediaContext
        if changed {
            #if os(iOS)
                screenshotMode = false
                screenshotVideo?.cancel()
                screenshotVideo = nil
            #endif
            imageView.clear()
            video?.onStatus = nil
            video?.onPoster = nil
            video?.stop()
            video?.view.removeFromSuperview()
            video = nil
            policyObservation = nil
            videoPosterRequested = false
            videoPosterResolved = false
            mediaGeneration &+= 1
            imagePixels = .zero
            failure = nil
            videoLoading = false
            hasVideoPoster = false
            loadPolicy = .cacheOnly
            userInitiated = false
            #if os(macOS)
                toolTip = nil
            #endif
            setStatus(nil)
            onError?(nil)
        }
        self.media = media
        self.emoji = emoji
        self.displayScale = displayScale
        self.mediaContext = mediaContext
        self.insetsArtwork = insetsArtwork
        let type = media.contentType.lowercased()
        isVideo = type.hasPrefix("video/")
        imageView.isHidden =
            isVideo
            && (failure != nil || !hasVideoPoster
                || (!videoLoading && video?.view.isHidden == false))
        if changed {
            guard let url = URL(string: media.url),
                (!isVideo && url.isFileURL)
                    || (["https", "http"].contains(url.scheme?.lowercased() ?? "")
                        && url.host != nil)
            else {
                showFailure(AppLanguage.localized("Sticker media URL is invalid."))
                return
            }
            if isVideo {
                guard let mediaContext else {
                    setStatus(AppLanguage.localized("Media not downloaded"))
                    updateAccessibility()
                    return
                }
                let cache = mediaContext.cache
                loadPolicy = mediaContext.loadPolicy
                policyObservation = mediaContext.loadPolicyChanges.sink { [weak self] policy in
                    self?.applyLoadPolicy(policy)
                }
                if let poster = cache.retrieveImageInMemoryCache(forKey: Self.posterKey(url)) {
                    installVideoPoster(poster)
                }
                let playback = StickerVideoPlayback(
                    url: url, contentType: type,
                    dataStore: mediaContext.stickerVideoDataStore)
                playback.onStatus = { [weak self] error, loading in
                    guard let self, self.failure == nil else { return }
                    self.videoLoading = loading
                    if let error {
                        self.showFailure(error)
                    } else {
                        if !loading { self.imageView.isHidden = true }
                        self.setStatus(nil)
                        self.refreshVisibility()
                        self.updateAccessibility()
                    }
                }
                playback.onPoster = { [weak self] image in
                    guard let self, self.allowsVideoNetwork, !self.hasVideoPoster else {
                        return
                    }
                    cache.store(image, forKey: Self.posterKey(url))
                    self.installVideoPoster(image)
                }
                video = playback
                addSubview(playback.view)
                // Keep status/error text above the otherwise noninteractive video.
                statusLabel.removeFromSuperview()
                addSubview(statusLabel)
                progress.removeFromSuperview()
                addSubview(progress)
                retryButton.removeFromSuperview()
                addSubview(retryButton)
                videoLoading = allowsVideoNetwork
                playback.view.isHidden = !videoLoading
            } else if !type.hasPrefix("image/") {
                showFailure(
                    AppLanguage.localized("Unsupported sticker media type: \(media.contentType)"))
                return
            }
        }
        layoutMedia()
        refreshVisibility()
        updateAccessibility()
    }

    func setVisible(_ visible: Bool) {
        requestedVisible = visible
        refreshVisibility()
    }

    func clear() {
        requestedVisible = false
        #if os(iOS)
            screenshotMode = false
            screenshotVideo?.cancel()
            screenshotVideo = nil
        #endif
        imageView.clear()
        video?.onStatus = nil
        video?.onPoster = nil
        video?.stop()
        video?.view.removeFromSuperview()
        video = nil
        policyObservation = nil
        videoPosterRequested = false
        videoPosterResolved = false
        mediaGeneration &+= 1
        media = nil
        mediaContext = nil
        failure = nil
        userInitiated = false
        videoLoading = false
        hasVideoPoster = false
        #if os(macOS)
            toolTip = nil
        #endif
        imagePixels = .zero
        setStatus(nil)
        updateProgress(visible: false)
        onError = nil
    }

    private var allowsVideoNetwork: Bool {
        loadPolicy.allowsNetwork(isVideo: true, userInitiated: userInitiated)
    }

    @objc private func retryMedia() {
        guard let media else { return }
        guard isVideo else {
            imageView.retryLoad()
            return
        }
        let context = mediaContext
        let emoji = emoji
        let scale = displayScale
        let insets = insetsArtwork
        let visible = requestedVisible
        let errorHandler = onError
        // Clear tears down WebKit and invalidates pending poster callbacks before
        // configure recreates playback; restore viewport visibility only afterward.
        clear()
        onError = errorHandler
        configure(
            media: media, emoji: emoji, displayScale: scale,
            mediaContext: context, insetsArtwork: insets)
        userInitiated = true
        videoLoading = allowsVideoNetwork && failure == nil
        video?.view.isHidden = !videoLoading
        setStatus(failure)
        setVisible(visible)
        updateAccessibility()
    }

    #if os(iOS)
        /// Prepares a frozen native surface, including uncached WebM first frames.
        /// The caller owns teardown via clear(), not a synthetic visible window.
        func prepareForScreenshot(presentation: UIView? = nil) async throws {
            try Task.checkCancellation()
            screenshotMode = true
            let readiness = ScreenshotMediaReadiness(
                timeoutError: screenshotError(
                    AppLanguage.localized("Sticker video playback failed.")))
            screenshotReadiness = readiness
            defer {
                if screenshotReadiness === readiness { screenshotReadiness = nil }
                readiness.close()
            }
            layoutIfNeeded()
            layoutMedia()
            let current = mediaGeneration
            guard let media, let url = URL(string: media.url), failure == nil else {
                throw screenshotError(
                    failure ?? AppLanguage.localized("Sticker media URL is invalid."))
            }
            video?.setVisible(false)
            video?.stop()
            video?.view.isHidden = true
            defer {
                screenshotVideo?.cancel()
                screenshotVideo = nil
            }
            if isVideo {
                if !hasVideoPoster {
                    restoreVideoPoster()
                    while !videoPosterResolved && !hasVideoPoster {
                        try readiness.check()
                        guard mediaGeneration == current, screenshotMode else {
                            throw CancellationError()
                        }
                        guard mediaContext != nil else {
                            throw screenshotError(AppLanguage.localized("Media not downloaded"))
                        }
                        try await readiness.wait()
                    }
                }
                if !hasVideoPoster {
                    guard allowsVideoNetwork, let mediaContext else {
                        throw screenshotError(AppLanguage.localized("Media not downloaded"))
                    }
                    guard let presentation else {
                        throw screenshotError(
                            AppLanguage.localized("Sticker video playback failed."))
                    }
                    let capture = StickerVideoScreenshot(
                        url: url, contentType: media.contentType.lowercased(),
                        presentation: presentation, dataStore: mediaContext.stickerVideoDataStore,
                        readiness: readiness)
                    screenshotVideo = capture
                    let poster = try await capture.image()
                    try Task.checkCancellation()
                    guard mediaGeneration == current, screenshotMode else {
                        throw CancellationError()
                    }
                    guard allowsVideoNetwork else {
                        throw screenshotError(AppLanguage.localized("Media not downloaded"))
                    }
                    mediaContext.cache.store(
                        poster, forKey: Self.posterKey(url), completionHandler: nil)
                    installVideoPoster(poster)
                }
            }
            imageView.isHidden = false
            statusLabel.isHidden = true
            retryButton.isHidden = true
            progress.stopAnimating()
            try await imageView.prepareForScreenshot(readiness: readiness)
            guard mediaGeneration == current, screenshotMode else { throw CancellationError() }
        }

        private func screenshotError(_ description: String) -> NSError {
            NSError(
                domain: "app.chahua.screenshot-media", code: 2,
                userInfo: [NSLocalizedDescriptionKey: description])
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layoutMedia()
            refreshVisibility()
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            observeScrolling()
            refreshVisibility()
        }
        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            observeScrolling()
            refreshVisibility()
        }
        override var isHidden: Bool { didSet { refreshVisibility() } }
        override var accessibilityElements: [Any]? {
            get {
                isVideo
                    ? (retryButton.isHidden ? [] : [retryButton])
                    : imageView.accessibilityElements
            }
            set {}
        }
        override var isAccessibilityElement: Bool {
            get { accessibilityElements?.isEmpty != false }
            set {}
        }
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard !isHidden, alpha > 0, bounds.contains(point) else { return nil }
            if !retryButton.isHidden,
                let hit = retryButton.hitTest(convert(point, to: retryButton), with: event)
            {
                return hit
            }
            guard !isVideo, !imageView.isHidden else { return nil }
            let hit = imageView.hitTest(convert(point, to: imageView), with: event)
            return hit === imageView ? nil : hit
        }
    #else
        override func layout() {
            super.layout()
            layoutMedia()
            refreshVisibility()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeScrolling()
            refreshVisibility()
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            observeScrolling()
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
        override func accessibilityChildren() -> [Any]? {
            isVideo
                ? (retryButton.isHidden ? [] : [retryButton])
                : imageView.accessibilityChildren()
        }
        override func isAccessibilityElement() -> Bool {
            accessibilityChildren()?.isEmpty != false
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard !isHidden, bounds.contains(local) else { return nil }
            if !retryButton.isHidden,
                let hit = retryButton.hitTest(local)
            {
                return hit
            }
            guard !isVideo, !imageView.isHidden else { return nil }
            let hit = imageView.hitTest(local)
            return hit === imageView ? nil : hit
        }
    #endif

    // Lazy SwiftUI cells can appear before entering the viewport. Scrolling moves
    // their ancestors, not their bounds, so layout callbacks alone cannot resume media.
    private func observeScrolling() {
        #if os(iOS)
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            let scroll = window == nil ? nil : ancestor as? UIScrollView
            guard observedScrollView !== scroll else { return }
            scrollObservation = nil
            observedScrollView = scroll
            scrollObservation = scroll?.observe(\.contentOffset) { [weak self] _, _ in
                // UIKit scroll mutations and their KVO delivery occur on the main thread.
                MainActor.assumeIsolated { self?.refreshVisibility() }
            }
        #else
            let clip = window == nil ? nil : enclosingScrollView?.contentView
            guard observedClipView !== clip else { return }
            if let observedClipView {
                NotificationCenter.default.removeObserver(
                    self, name: NSView.boundsDidChangeNotification, object: observedClipView)
            }
            observedClipView = clip
            if let clip {
                clip.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(scrolled),
                    name: NSView.boundsDidChangeNotification, object: clip)
            }
        #endif
    }

    @objc private func scrolled() { refreshVisibility() }

    @objc private func visibilityChanged(_ notification: Notification) {
        #if os(iOS)
            if let scene = notification.object as? UIScene, scene !== window?.windowScene { return }
            if notification.name == UIApplication.willResignActiveNotification
                || notification.name == UIScene.willDeactivateNotification
            {
                imageView.setVisible(false)
                video?.setVisible(false)
                return
            }
        #endif
        refreshVisibility()
    }

    private func refreshVisibility() {
        #if os(iOS)
            if screenshotMode { return }
        #endif
        #if os(iOS)
            let inViewport =
                observedScrollView.map { convert(bounds, to: $0).intersects($0.bounds) } ?? true
            let visible = requestedVisible && timelineMediaIsVisible && inViewport
        #else
            let visible =
                requestedVisible && window?.isVisible == true && window?.isMiniaturized == false
                && window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
                && !visibleRect.isEmpty
                && NSApp.isActive
        #endif
        imageView.setVisible(visible && !isVideo && failure == nil)
        if isVideo, let video {
            let allowsNetwork = allowsVideoNetwork
            if visible { restoreVideoPoster() }
            video.setVisible(visible && failure == nil && allowsNetwork)
            if failure == nil, !allowsNetwork {
                setStatus(hasVideoPoster ? nil : AppLanguage.localized("Media not downloaded"))
            }
        }
        updateProgress(visible: visible)
    }

    private func applyLoadPolicy(_ policy: MediaLoadPolicy) {
        let previouslyAllowed = allowsVideoNetwork
        loadPolicy = policy
        let allowsNetwork = allowsVideoNetwork
        #if os(iOS)
            if screenshotMode {
                if !allowsNetwork { screenshotVideo?.cancel() }
                return
            }
        #endif
        guard previouslyAllowed != allowsNetwork, let video else { return }
        if !allowsNetwork { video.stop() }
        video.view.isHidden = !allowsNetwork
        videoLoading = allowsNetwork
        failure = nil
        imageView.isHidden = !hasVideoPoster
        setStatus(nil)
        refreshVisibility()
        updateAccessibility()
    }

    private func restoreVideoPoster() {
        guard !hasVideoPoster, !videoPosterRequested, let cache = mediaContext?.cache,
            let media, let url = URL(string: media.url)
        else { return }
        videoPosterRequested = true
        let generation = mediaGeneration
        cache.retrieveImage(forKey: Self.posterKey(url), options: .init(nil)) {
            [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.mediaGeneration == generation else { return }
                self.videoPosterResolved = true
                #if os(iOS)
                    defer { self.screenshotReadiness?.signal() }
                #endif
                guard let image = try? result.get().image else { return }
                self.installVideoPoster(image)
                self.refreshVisibility()
                self.updateAccessibility()
            }
        }
    }

    private func layoutMedia() {
        // Fit the full rectangular surface, not its inscribed square. Picker
        // cells keep padding; measured timeline frames already bound the artwork.
        let slot =
            insetsArtwork
            ? bounds.insetBy(dx: bounds.width * 0.12, dy: bounds.height * 0.12) : bounds
        let size = StickerMediaLayout.size(for: media, fitting: slot.size)
        let artwork = CGRect(
            x: slot.midX - size.width / 2, y: slot.midY - size.height / 2,
            width: size.width, height: size.height)
        imageView.frame = artwork
        video?.view.frame = artwork
        #if os(iOS)
            progress.center = CGPoint(x: bounds.midX, y: bounds.midY)
        #else
            progress.frame = CGRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
        #endif
        let retryVisible = !retryButton.isHidden
        let buttonHeight = min(bounds.height, 32)
        retryButton.frame = CGRect(
            x: max(0, bounds.midX - 42),
            y: min(max(0, bounds.height - buttonHeight), (bounds.height - buttonHeight) / 2 + 24),
            width: min(bounds.width, 84), height: buttonHeight)
        let height = min(bounds.height, 56)
        statusLabel.frame = CGRect(
            x: 4, y: max(0, (bounds.height - height) / 2 - (retryVisible ? 16 : 0)),
            width: max(0, bounds.width - 8), height: height)
        guard let media, !isVideo, failure == nil, artwork.width > 0, artwork.height > 0 else {
            return
        }
        let pixels = CGSize(
            width: ceil(artwork.width * displayScale), height: ceil(artwork.height * displayScale))
        guard pixels != imagePixels else { return }
        imagePixels = pixels
        // Image failures belong to TimelineImageView, whose native Retry must stay
        // visible rather than being replaced by the video failure surface.
        imageView.onLoadFailure = { [weak self] error in self?.onError?(error) }
        imageView.configure(
            url: URL(string: media.url), contentMode: .fit,
            animates: RemoteImageFormat.isAnimated(contentType: media.contentType),
            showsBlurredBackdrop: false, thumbnailPixelSize: pixels, mediaContext: mediaContext)
    }

    private func showFailure(_ description: String) {
        failure = description
        imageView.isHidden = true
        videoLoading = false
        updateProgress(visible: false)
        imageView.setVisible(false)
        video?.setVisible(false)
        let caption = bounds.width < 120 ? AppLanguage.localized("Failed") : description
        setStatus(emoji.isEmpty ? caption : "\(emoji)\n\(caption)")
        #if os(macOS)
            toolTip = description
        #endif
        updateAccessibility()
        onError?(description)
    }

    private static func posterKey(_ url: URL) -> String {
        "sticker-video-poster:" + url.absoluteString
    }

    private func installVideoPoster(_ image: StickerNativeImage) {
        #if os(iOS)
            let pixels = image.cgImage
        #else
            var proposed = CGRect(origin: .zero, size: image.size)
            let pixels = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
        #endif
        guard let pixels else { return }
        hasVideoPoster = true
        imageView.configureLocal(
            image: pixels, contentMode: .fit, showsBlurredBackdrop: false, isLoading: false)
        imageView.isHidden = failure != nil || (!videoLoading && video?.view.isHidden == false)
    }

    private func updateProgress(visible: Bool) {
        let loading = videoLoading && !hasVideoPoster && failure == nil && visible
        #if os(iOS)
            if loading { progress.startAnimating() } else { progress.stopAnimating() }
        #else
            if loading { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        #endif
    }

    private func setStatus(_ text: String?) {
        #if os(iOS)
            statusLabel.text = text
        #else
            statusLabel.stringValue = text ?? ""
        #endif
        statusLabel.isHidden = text == nil
        updateRetryVisibility()
    }

    private func updateRetryVisibility() {
        let hidden =
            media == nil || !isVideo
            || (failure == nil && (allowsVideoNetwork || hasVideoPoster))
        guard retryButton.isHidden != hidden else { return }
        retryButton.isHidden = hidden
        #if os(iOS)
            setNeedsLayout()
        #else
            needsLayout = true
        #endif
    }

    private func updateAccessibility() {
        updateRetryVisibility()
        let label =
            emoji.isEmpty
            ? AppLanguage.localized("Sticker") : AppLanguage.localized("Sticker \(emoji)")
        let unavailable =
            isVideo && !allowsVideoNetwork && !hasVideoPoster
            ? AppLanguage.localized("Media not downloaded") : nil
        #if os(iOS)
            accessibilityLabel = label
            accessibilityValue =
                failure
                ?? unavailable
                ?? (videoLoading && !hasVideoPoster
                    ? AppLanguage.localized("Loading sticker") : nil)
        #else
            setAccessibilityLabel(label)
            setAccessibilityValue(
                failure
                    ?? unavailable
                    ?? (videoLoading && !hasVideoPoster
                        ? AppLanguage.localized("Loading sticker") : nil))
        #endif
    }
}

/// WebKit is intentional: SwiftUI/AVPlayer does not provide WebKit's WebM
/// demuxing/codec support. A control-free native WKWebView streams the original
/// signed media URL, rather than downloading a whole video into Data or a blob.
/// WebM requires iOS/iPadOS 17.4 (macOS support predates our minimum deployment):
/// https://webkit.org/blog/15063/webkit-features-in-safari-17-4/#media
/// VP9-alpha compositing remains an upstream limitation on affected WebKit builds:
/// https://bugs.webkit.org/show_bug.cgi?id=275908
@MainActor
private final class StickerVideoPlayback: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let view: WKWebView
    var onStatus: ((String?, Bool) -> Void)?
    var onPoster: ((StickerNativeImage) -> Void)?
    private var snapshotPending = false
    private let url: URL
    private let contentType: String
    private var visible = false
    private var loaded = false
    private var token = UUID().uuidString
    private var navigation: WKNavigation?

    init(url: URL, contentType: String, dataStore: WKWebsiteDataStore) {
        self.url = url
        self.contentType = contentType
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
            configuration.allowsInlineMediaPlayback = true
            configuration.allowsPictureInPictureMediaPlayback = false
        #endif
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        // A weak relay avoids the user-content-controller/owner retain cycle.
        configuration.userContentController.add(
            StickerVideoMessageRelay(owner: self), name: "sticker")
        view.navigationDelegate = self
        #if os(iOS)
            view.isOpaque = false
            view.backgroundColor = .clear
            view.scrollView.backgroundColor = .clear
            view.scrollView.isScrollEnabled = false
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
        #else
            view.underPageBackgroundColor = .clear
            view.setAccessibilityElement(false)
        #endif
    }

    func setVisible(_ visible: Bool) {
        guard self.visible != visible else { return }
        self.visible = visible
        if visible { start() } else { view.evaluateJavaScript("window.stickerSetVisible?.(false)") }
    }

    func stop() {
        visible = false
        guard loaded else { return }
        loaded = false
        navigation = nil
        token = UUID().uuidString
        view.evaluateJavaScript(
            "(() => { const v = document.querySelector('video'); if (v) { v.pause(); v.removeAttribute('src'); v.load(); } })()"
        )
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }

    private func start() {
        guard !loaded else {
            view.evaluateJavaScript("window.stickerSetVisible?.(true)")
            return
        }
        #if os(iOS)
            if contentType.hasPrefix("video/webm"), #unavailable(iOS 17.4) {
                onStatus?(AppLanguage.localized("WebM stickers require iOS 17.4 or later."), false)
                return
            }
        #endif
        loaded = true
        let identifier = token
        let source = Self.jsonString(url.absoluteString)
        let type = Self.jsonString(contentType)
        let document = """
            <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; media-src https: http:; script-src 'unsafe-inline'; style-src 'unsafe-inline'">
            <style>html,body{margin:0;width:100%;height:100%;overflow:hidden;background:transparent}video{width:100%;height:100%;object-fit:contain;pointer-events:none}</style></head>
            <body><video muted loop playsinline preload="metadata" disablepictureinpicture></video><script>
            const v = document.querySelector('video');
            const report = (status) => window.webkit.messageHandlers.sticker.postMessage({token:'\(identifier)',status});
            v.muted = true;
            v.addEventListener('loadeddata', () => report('ready'));
            v.addEventListener('playing', () => report('ready'));
            v.addEventListener('error', () => report('error:' + (v.error ? v.error.code : 0)));
            window.stickerSetVisible = active => {
                if (!active) { v.pause(); return; }
                v.play().catch(e => {
                    if (e.name !== 'AbortError') report(e.name === 'NotSupportedError' ? 'unsupported' : 'playback');
                });
            };
            if (!v.canPlayType(\(type))) report('unsupported');
            else v.src = \(source);
            </script></body></html>
            """
        onStatus?(nil, true)
        navigation = view.loadHTMLString(document, baseURL: nil)
    }

    fileprivate func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        guard loaded, let body = message.body as? [String: String], body["token"] == token else {
            return
        }
        switch body["status"] {
        case "ready":
            onStatus?(nil, false)
            capturePoster()
        case "unsupported", "error:4":
            onStatus?(
                AppLanguage.localized("This device cannot decode this sticker’s video format."),
                false)
        case "error:2":
            onStatus?(AppLanguage.localized("Sticker video could not be downloaded."), false)
        case "error:3":
            onStatus?(
                AppLanguage.localized("Sticker video is damaged or uses an unsupported codec."),
                false)
        default: onStatus?(AppLanguage.localized("Sticker video playback failed."), false)
        }
    }

    private func capturePoster() {
        guard visible, onPoster != nil, !snapshotPending, !view.bounds.isEmpty else { return }
        snapshotPending = true
        let capturedToken = token
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        view.takeSnapshot(with: configuration) { [weak self] image, _ in
            guard let self, self.loaded, self.token == capturedToken else { return }
            self.snapshotPending = false
            guard let image else { return }
            self.onPoster?(image)
            self.onPoster = nil
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard loaded, navigation === self.navigation else { return }
        webView.evaluateJavaScript("window.stickerSetVisible?.(\(visible ? "true" : "false"))")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard loaded, navigation === self.navigation else { return }
        onStatus?(AppLanguage.localized("Sticker video could not be loaded."), false)
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard loaded else { return }
        onStatus?(AppLanguage.localized("Sticker video playback was interrupted."), false)
    }

    private static func jsonString(_ value: String) -> String {
        // JSON quoting plus '<' escaping prevents a server URL closing our script.
        let data = try! JSONEncoder().encode(value)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003c")
    }
}

@MainActor
private final class StickerVideoMessageRelay: NSObject, WKScriptMessageHandler {
    weak var owner: StickerVideoPlayback?
    init(owner: StickerVideoPlayback) { self.owner = owner }
    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        owner?.userContentController(userContentController, didReceive: message)
    }
}

#if os(iOS)
    /// WebKit decodes a paused first frame in the preview's visible loading area:
    /// detached video documents are suspended by WebKit. A canvas makes the
    /// decoded pixels part of a native snapshot, without playback or cross-origin
    /// pixel readback (signed media URLs need not grant canvas CORS access).
    @MainActor
    private final class StickerVideoScreenshot: NSObject, WKScriptMessageHandler,
        WKNavigationDelegate
    {
        private let view: WKWebView
        private let url: URL
        private let contentType: String
        private let token = UUID().uuidString
        private let readiness: ScreenshotMediaReadiness
        private var result: Result<UIImage, Error>? {
            didSet { readiness.signal() }
        }
        private var stopped = false
        private var snapshotPending = false

        init(
            url: URL, contentType: String, presentation: UIView, dataStore: WKWebsiteDataStore,
            readiness: ScreenshotMediaReadiness
        ) {
            self.readiness = readiness
            self.url = url
            self.contentType = contentType
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = dataStore
            configuration.mediaTypesRequiringUserActionForPlayback = []
            configuration.allowsInlineMediaPlayback = true
            configuration.allowsPictureInPictureMediaPlayback = false
            view = WKWebView(frame: presentation.bounds, configuration: configuration)
            super.init()
            view.isOpaque = false
            view.backgroundColor = .clear
            view.scrollView.backgroundColor = .clear
            view.scrollView.isScrollEnabled = false
            view.isUserInteractionEnabled = false
            view.navigationDelegate = self
            configuration.userContentController.add(self, name: "stickerScreenshot")
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            presentation.addSubview(view)
        }

        func image() async throws -> UIImage {
            defer { stop() }
            try Task.checkCancellation()
            guard !view.bounds.isEmpty else { throw failure }
            if contentType.hasPrefix("video/webm"), #unavailable(iOS 17.4) {
                throw error(AppLanguage.localized("WebM stickers require iOS 17.4 or later."))
            }
            let source = Self.jsonString(url.absoluteString)
            let type = Self.jsonString(contentType)
            let width = Int(ceil(view.bounds.width * 2))
            let height = Int(ceil(view.bounds.height * 2))
            let document = """
                <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; media-src https: http:; script-src 'unsafe-inline'; style-src 'unsafe-inline'">
                <style>html,body{margin:0;width:100%;height:100%;overflow:hidden;background:transparent}
                video,canvas{position:absolute;inset:0;width:100%;height:100%}</style></head>
                <body><video muted playsinline preload="auto" disablepictureinpicture></video>
                <canvas width="\(width)" height="\(height)"></canvas><script>
                const v=document.querySelector('video'), c=document.querySelector('canvas');
                let copied=false;
                const report=status=>window.webkit.messageHandlers.stickerScreenshot.postMessage({token:'\(token)',status});
                v.muted=true;v.defaultMuted=true;v.volume=0;v.autoplay=false;v.loop=false;
                const copy=()=>{
                    if(copied || v.readyState<2 || !v.videoWidth || !v.videoHeight) return;
                    v.pause();
                    try {
                        const ctx=c.getContext('2d');
                        const s=Math.min(c.width/v.videoWidth,c.height/v.videoHeight);
                        const w=v.videoWidth*s,h=v.videoHeight*s;
                        ctx.clearRect(0,0,c.width,c.height);
                        ctx.drawImage(v,(c.width-w)/2,(c.height-h)/2,w,h);
                        copied=true;report('ready');
                    } catch(e) { report('error'); }
                };
                v.addEventListener('loadeddata',copy);
                v.addEventListener('loadedmetadata',()=>{v.currentTime=0;copy();});
                v.addEventListener('seeked',copy);
                v.addEventListener('error',()=>report('error'));
                if(!v.canPlayType(\(type))) report('unsupported');
                else {v.src=\(source);v.load();}
                </script></body></html>
                """
            view.loadHTMLString(document, baseURL: nil)
            while true {
                try readiness.check()
                if let result { return try result.get() }
                try await readiness.wait()
            }
        }

        func cancel() {
            if result == nil { result = .failure(CancellationError()) }
            stop()
        }

        private func stop() {
            guard !stopped else { return }
            stopped = true
            view.configuration.userContentController.removeScriptMessageHandler(
                forName: "stickerScreenshot")
            view.navigationDelegate = nil
            view.evaluateJavaScript(
                "(() => {const v=document.querySelector('video');if(v){v.pause();v.removeAttribute('src');v.load();}})()"
            )
            view.stopLoading()
            view.loadHTMLString("", baseURL: nil)
            view.removeFromSuperview()
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            guard !stopped, result == nil,
                let body = message.body as? [String: String], body["token"] == token
            else { return }
            guard body["status"] == "ready" else {
                result = .failure(
                    body["status"] == "unsupported"
                        ? error(
                            AppLanguage.localized(
                                "This device cannot decode this sticker’s video format."))
                        : failure)
                return
            }
            guard !snapshotPending else { return }
            snapshotPending = true
            let configuration = WKSnapshotConfiguration()
            configuration.rect = view.bounds
            configuration.snapshotWidth = NSNumber(value: Double(view.bounds.width * 2))
            configuration.afterScreenUpdates = true
            view.takeSnapshot(with: configuration) { [weak self] image, _ in
                guard let self, !self.stopped, self.result == nil else { return }
                guard let image, image.cgImage != nil else {
                    self.result = .failure(self.failure)
                    return
                }
                self.result = .success(image)
            }
        }

        func webView(
            _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error
        ) {
            if !stopped, result == nil { result = .failure(failure) }
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            self.webView(webView, didFail: navigation, withError: error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if !stopped, result == nil { result = .failure(failure) }
        }

        private var failure: NSError {
            error(AppLanguage.localized("Sticker video playback failed."))
        }

        private func error(_ description: String) -> NSError {
            NSError(
                domain: "app.chahua.screenshot-media", code: 3,
                userInfo: [NSLocalizedDescriptionKey: description])
        }

        private static func jsonString(_ value: String) -> String {
            let data = try! JSONEncoder().encode(value)
            return String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "<", with: "\\u003c")
        }
    }
#endif
