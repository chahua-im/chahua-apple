#if os(macOS)
    import ChahuaAPI
    import AVKit
    import AppKit
    import Combine
    import Kingfisher
    import QuartzCore
    import SwiftUI

    /// AppKit owns magnification, clip-view panning and gesture phases here: a SwiftUI
    /// drag layered over a scroll view cannot reliably keep paging out of a live pinch.
    struct ImageDetailPlatformView: NSViewRepresentable {
        let gallery: MessageImageGallery
        let mediaContext: AppMediaContext?
        let onDismiss: () -> Void
        var playbackClearance: CGFloat = 0
        var onHeaderLayout: ((CGFloat) -> Void)? = nil

        func makeNSView(context: Context) -> MessageImageDetailMacView {
            MessageImageDetailMacView(
                gallery: gallery, mediaContext: mediaContext, onDismiss: onDismiss)
        }

        func updateNSView(_ nsView: MessageImageDetailMacView, context: Context) {
            nsView.onDismiss = onDismiss
            nsView.onHeaderLayout = onHeaderLayout
            nsView.playbackClearance = playbackClearance
            nsView.updateGallery(gallery)
        }

        static func dismantleNSView(_ nsView: MessageImageDetailMacView, coordinator: ()) {
            nsView.invalidate()
        }
    }

    @MainActor
    final class MessageImageDetailMacView: NSView, NSMenuItemValidation {
        var onDismiss: () -> Void
        var onHeaderLayout: ((CGFloat) -> Void)?
        var playbackClearance: CGFloat = 0 {
            didSet { if playbackClearance != oldValue { needsLayout = true } }
        }
        private var reportedHeaderBottom: CGFloat = 0

        private enum DragAxis { case undecided, horizontal, vertical, pan }

        private(set) var gallery: MessageImageGallery
        private let mediaContext: AppMediaContext?
        private let backdrop = NSView()
        private let viewport = MessageImageDetailMacContainer()
        private let chrome = MessageImageDetailMacContainer()
        private let closeButton = NSButton()
        private let moreButton = NSButton()
        private let loopButton = NSButton()
        private var loopEnabled = true
        private var chromeIsHidden = false
        private var chromeHideTask: Task<Void, Never>?
        private var interactionMonitor: Any?
        private var interactionTrackingArea: NSTrackingArea?
        private var suppressedMouseButton: Int?
        private var menuIsTracking = false
        private var accessibilityInteractionObservation: AnyCancellable?
        private var keyboardInteraction = false
        private let headerBackground: NSView = {
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView()
                glass.style = .regular
                glass.cornerRadius = 24
                return glass
            }
            let effect = NSVisualEffectView()
            effect.material = .menu
            effect.blendingMode = .withinWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 24
            effect.layer?.masksToBounds = true
            return effect
        }()
        private let headerContent = NSView()
        private var buttonGlassSurfaces: [(button: NSButton, glass: NSView)] = []
        private let titleLabel = NSTextField(labelWithString: "")
        private let timeLabel = NSTextField(labelWithString: "")
        private var mediaActionTask: Task<Void, Never>?
        private let toastBackground = NSVisualEffectView()
        private let toastLabel = NSTextField(wrappingLabelWithString: "")
        private var toastDismissTask: Task<Void, Never>?
        private let previousButton = NSButton()
        private let nextButton = NSButton()
        private let countLabel = NSTextField(labelWithString: "")
        private let fileNameLabel = NSTextField(labelWithString: "")
        private var pages: [Int: MessageImageDetailMacPage] = [:]
        private var selectedIndex: Int
        private var dragAxis = DragAxis.undecided
        private var translation = CGPoint.zero
        private var displayOffset = CGPoint.zero
        private var velocity = CGPoint.zero
        private var lastTimestamp: TimeInterval = 0
        private var lastMousePoint: CGPoint?
        private var wheelEndTask: Task<Void, Never>?
        private var scrollPansImage = false
        private var isMagnifying = false
        private var isTransitioning = false
        private var isDismissing = false
        private var isInvalidated = false
        private var didDismiss = false
        private var didPresent = false
        private var animationGeneration = 0
        private weak var owningWindow: NSWindow?
        private weak var previousFirstResponder: NSResponder?

        private var activePage: MessageImageDetailMacPage? { pages[selectedIndex] }
        private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        private var pageStride: CGFloat { viewport.bounds.width + 32 }
        private var acceptsInteraction: Bool { !isInvalidated && !isDismissing && !isTransitioning }

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { !isInvalidated && !isDismissing }
        override var mouseDownCanMoveWindow: Bool { false }

        init(
            gallery: MessageImageGallery, mediaContext: AppMediaContext?,
            onDismiss: @escaping () -> Void
        ) {
            self.gallery = gallery
            self.mediaContext = mediaContext
            self.onDismiss = onDismiss
            selectedIndex = gallery.selectedIndex
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            setAccessibilityElement(false)
            setAccessibilityRole(.group)
            setAccessibilityLabel(AppLanguage.localized("Image viewer"))
            appearance = NSAppearance(named: .darkAqua)

            backdrop.wantsLayer = true
            backdrop.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.97).cgColor
            backdrop.setAccessibilityHidden(true)
            addSubview(backdrop)
            viewport.wantsLayer = true
            viewport.layer?.masksToBounds = true
            viewport.setAccessibilityElement(false)
            viewport.setAccessibilityRole(.group)
            viewport.setAccessibilityIdentifier("image-detail-viewport")
            addSubview(viewport)
            chrome.setAccessibilityElement(false)
            addSubview(chrome)

            configureButton(
                closeButton, symbol: "chevron.left", label: AppLanguage.localized("Back"),
                action: #selector(close))
            configureButton(
                moreButton, symbol: "ellipsis", label: AppLanguage.localized("More"),
                action: #selector(showImageMenu))
            configureButton(
                loopButton, symbol: "repeat", label: AppLanguage.localized("Loop"),
                action: #selector(toggleLoop))
            loopButton.setButtonType(.toggle)
            loopButton.state = .on
            // This viewer already owns native gestures and buttons. Keep its floating
            // chrome native too, with transparent content inside the system glass.
            if #available(macOS 26, *), let glass = headerBackground as? NSGlassEffectView {
                glass.contentView = headerContent
            } else {
                headerBackground.addSubview(headerContent)
            }
            chrome.addSubview(headerBackground)
            titleLabel.stringValue = gallery.conversationTitle ?? AppLanguage.localized("Image")
            titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
            titleLabel.textColor = .white
            titleLabel.alignment = .center
            titleLabel.lineBreakMode = .byTruncatingTail
            headerContent.addSubview(titleLabel)
            if let sentAt = gallery.sentAt {
                timeLabel.stringValue = sentAt.formatted(
                    .dateTime.locale(AppLanguage.selected.locale)
                        .year().month(.abbreviated).day().hour().minute())
            }
            timeLabel.font = .systemFont(ofSize: 12)
            timeLabel.textColor = .secondaryLabelColor
            timeLabel.alignment = .center
            timeLabel.lineBreakMode = .byTruncatingTail
            headerContent.addSubview(timeLabel)
            configureButton(
                previousButton, symbol: "chevron.left",
                label: AppLanguage.localized("Previous image"),
                action: #selector(previousImage))
            configureButton(
                nextButton, symbol: "chevron.right", label: AppLanguage.localized("Next image"),
                action: #selector(nextImage))
            countLabel.textColor = .white
            countLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
            countLabel.alignment = .center
            countLabel.setAccessibilityIdentifier("image-detail-position")
            chrome.addSubview(countLabel)
            fileNameLabel.textColor = .white.withAlphaComponent(0.8)
            fileNameLabel.font = .systemFont(ofSize: 13)
            fileNameLabel.alignment = .center
            fileNameLabel.lineBreakMode = .byTruncatingMiddle
            chrome.addSubview(fileNameLabel)
            toastBackground.material = .hudWindow
            toastBackground.blendingMode = .withinWindow
            toastBackground.state = .active
            toastBackground.wantsLayer = true
            toastBackground.layer?.cornerRadius = 14
            toastBackground.layer?.masksToBounds = true
            toastBackground.isHidden = true
            toastLabel.font = .systemFont(ofSize: 14, weight: .medium)
            toastLabel.textColor = .white
            toastLabel.alignment = .center
            toastLabel.setAccessibilityIdentifier("image-save-result")
            toastBackground.addSubview(toastLabel)
            chrome.addSubview(toastBackground)
            closeButton.nextKeyView = moreButton
            moreButton.nextKeyView = loopButton
            loopButton.nextKeyView = previousButton
            previousButton.nextKeyView = nextButton
            nextButton.nextKeyView = closeButton

            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(accessibilityOptionsChanged),
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(menuTrackingBegan),
                name: NSMenu.didBeginTrackingNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(menuTrackingEnded),
                name: NSMenu.didEndTrackingNotification, object: nil)
            accessibilityInteractionObservation = Publishers.CombineLatest(
                NSWorkspace.shared.publisher(for: \.isVoiceOverEnabled),
                NSWorkspace.shared.publisher(for: \.isSwitchControlEnabled)
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.noteInteraction() }
            refreshPages()
        }

        required init?(coder: NSCoder) { nil }

        deinit {
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            NotificationCenter.default.removeObserver(self)
            chromeHideTask?.cancel()
            if let interactionMonitor { NSEvent.removeMonitor(interactionMonitor) }
            wheelEndTask?.cancel()
            mediaActionTask?.cancel()
            toastDismissTask?.cancel()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !isInvalidated, !didPresent else { return }
            didPresent = true
            owningWindow = window
            previousFirstResponder = window.firstResponder
            window.makeFirstResponder(self)
            layoutSubtreeIfNeeded()
            installInteractionMonitor()
            scheduleChromeHide()
            if !reduceMotion {
                alphaValue = 0
                NSAnimationContext.runAnimationGroup { animation in
                    animation.duration = 0.16
                    self.animator().alphaValue = 1
                }
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                chromeHideTask?.cancel()
                chromeHideTask = nil
                if let interactionMonitor { NSEvent.removeMonitor(interactionMonitor) }
                interactionMonitor = nil
                mediaActionTask?.cancel()
                mediaActionTask = nil
                restoreFocus()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        func invalidate() {
            guard !isInvalidated else { return }
            restoreFocus()
            isInvalidated = true
            chromeHideTask?.cancel()
            chromeHideTask = nil
            if let interactionMonitor { NSEvent.removeMonitor(interactionMonitor) }
            interactionMonitor = nil
            NotificationCenter.default.removeObserver(self)
            animationGeneration += 1
            wheelEndTask?.cancel()
            wheelEndTask = nil
            mediaActionTask?.cancel()
            mediaActionTask = nil
            toastDismissTask?.cancel()
            toastDismissTask = nil
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            for page in pages.values { page.cancel() }
            pages.removeAll()
        }

        private func restoreFocus() {
            guard let window = owningWindow else { return }
            defer {
                owningWindow = nil
                previousFirstResponder = nil
            }
            guard
                window.firstResponder === self
                    || (window.firstResponder as? NSView)?.isDescendant(of: self) == true
            else { return }
            if let view = previousFirstResponder as? NSView, view.window === window,
                window.makeFirstResponder(view)
            {
                return
            }
            if let controller = previousFirstResponder as? NSViewController,
                controller.isViewLoaded, controller.view.window === window,
                window.makeFirstResponder(controller)
            {
                return
            }
            window.makeFirstResponder(nil)
        }

        private func configureButton(
            _ button: NSButton, symbol: String, label: String, action: Selector
        ) {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.symbolConfiguration = NSImage.SymbolConfiguration(
                pointSize: 16, weight: .semibold)
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.contentTintColor = .white
            button.wantsLayer = true
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView()
                glass.style = .regular
                glass.cornerRadius = 20
                if #available(macOS 27, *) { glass.effectIsInteractive = true }
                // A sibling behind the transparent button preserves its native cell,
                // hit region and key-view behavior without painting over the effect.
                glass.setAccessibilityHidden(true)
                chrome.addSubview(glass)
                buttonGlassSurfaces.append((button, glass))
            } else {
                button.layer?.backgroundColor = NSColor(white: 0.15, alpha: 0.8).cgColor
                button.layer?.cornerRadius = 20
            }
            button.target = self
            button.action = action
            button.toolTip = label
            button.setAccessibilityLabel(label)
            chrome.addSubview(button)
        }

        func updateGallery(_ updated: MessageImageGallery) {
            guard !isInvalidated, updated.id == gallery.id, updated.items != gallery.items else {
                return
            }
            let previous = gallery
            gallery = updated
            mediaActionTask?.cancel()
            mediaActionTask = nil
            for index in Array(pages.keys) where previous.items[index] != updated.items[index] {
                pages[index]?.cancel()
                pages.removeValue(forKey: index)?.removeFromSuperview()
            }
            refreshPages()
        }

        private func refreshPages() {
            let first = max(0, selectedIndex - 1)
            let last = min(gallery.items.count - 1, selectedIndex + 1)
            for index in Array(pages.keys) where index < first || index > last {
                pages[index]?.cancel()
                pages.removeValue(forKey: index)?.removeFromSuperview()
            }
            for index in first...last {
                if pages[index] == nil {
                    let page = MessageImageDetailMacPage(
                        item: gallery.items[index], mediaContext: mediaContext,
                        userInitiated: index == gallery.selectedIndex)
                    page.onZoomChanged = { [weak self] in self?.updateControls() }
                    page.videoView?.loopEnabled = loopEnabled
                    page.videoView?.onPlaybackChanged = { [weak self] in
                        guard let self, self.selectedIndex == index else { return }
                        if self.activePage?.videoView?.isPlaying != true {
                            self.setChromeHidden(false)
                        }
                        self.scheduleChromeHide()
                    }
                    page.onRetry = { [weak self] in
                        guard let self else { return }
                        self.window?.makeFirstResponder(self)
                    }
                    pages[index] = page
                    viewport.addSubview(page)
                }
                pages[index]?.setActive(index == selectedIndex, reduceMotion: reduceMotion)
                pages[index]?.setAccessibilityHidden(index != selectedIndex)
            }
            updateControls()
            setChromeHidden(false)
            scheduleChromeHide()
            needsLayout = true
            layoutSubtreeIfNeeded()
        }

        private func updateControls() {
            let canPage = acceptsInteraction && !isMagnifying && activePage?.isAtFit == true
            previousButton.isEnabled = canPage && selectedIndex > 0
            nextButton.isEnabled = canPage && selectedIndex + 1 < gallery.items.count
            previousButton.isHidden = gallery.items.count == 1
            nextButton.isHidden = gallery.items.count == 1
            for surface in buttonGlassSurfaces {
                surface.glass.isHidden = surface.button.isHidden
            }
            countLabel.stringValue = AppLanguage.localized(
                "\(selectedIndex + 1) of \(gallery.items.count)")
            countLabel.isHidden = gallery.items.count == 1
            fileNameLabel.stringValue = gallery.items[selectedIndex].fileName
            moreButton.isEnabled =
                acceptsInteraction && mediaActionTask == nil
                && gallery.items[selectedIndex].state == .available
            nextButton.nextKeyView =
                activePage?.retryButton.isHidden == false ? activePage?.retryButton : closeButton
            activePage?.retryButton.nextKeyView = closeButton
            loopButton.state = loopEnabled ? .on : .off
            loopButton.contentTintColor = loopEnabled ? .controlAccentColor : .white
            loopButton.isEnabled = acceptsInteraction
            moreButton.nextKeyView = activePage?.videoView == nil ? previousButton : loopButton
            updateChromeVisibility()
        }

        @objc private func accessibilityOptionsChanged() {
            for (index, page) in pages {
                page.setActive(index == selectedIndex, reduceMotion: reduceMotion)
            }
            noteInteraction()
        }

        @objc private func toggleLoop() {
            guard acceptsInteraction else { return }
            loopEnabled.toggle()
            for page in pages.values { page.videoView?.loopEnabled = loopEnabled }
            noteInteraction()
            updateControls()
        }

        private func setChromeHidden(_ hidden: Bool) {
            chromeIsHidden = hidden
            updateChromeVisibility()
        }

        private func updateChromeVisibility() {
            // A reveal restores every gallery control. Escape always dismisses, and
            // keyboard/accessibility interaction prevents the timeout entirely.
            closeButton.isHidden = chromeIsHidden
            headerBackground.isHidden = chromeIsHidden
            moreButton.isHidden = chromeIsHidden
            loopButton.isHidden = chromeIsHidden || activePage?.videoView == nil
            previousButton.isHidden = chromeIsHidden || gallery.items.count == 1
            nextButton.isHidden = chromeIsHidden || gallery.items.count == 1
            countLabel.isHidden = chromeIsHidden || gallery.items.count == 1
            fileNameLabel.isHidden = chromeIsHidden
            for surface in buttonGlassSurfaces {
                surface.glass.isHidden = surface.button.isHidden
            }
        }

        private func noteInteraction() {
            setChromeHidden(false)
            scheduleChromeHide()
        }

        private func scheduleChromeHide() {
            chromeHideTask?.cancel()
            chromeHideTask = nil
            guard !chromeIsHidden, !isInvalidated, !isDismissing,
                window != nil, activePage?.videoView?.isPlaying == true
            else { return }
            chromeHideTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.chromeHideTask = nil
                guard self.activePage?.videoView?.isPlaying == true else {
                    self.setChromeHidden(false)
                    return
                }
                if self.shouldKeepChromeVisible {
                    self.scheduleChromeHide()
                } else {
                    self.setChromeHidden(true)
                }
            }
        }

        private var shouldKeepChromeVisible: Bool {
            guard let window else { return true }
            if NSEvent.pressedMouseButtons != 0 || menuIsTracking || keyboardInteraction
                || isTransitioning || isMagnifying || !NSApp.isActive
                || NSWorkspace.shared.isVoiceOverEnabled
                || NSWorkspace.shared.isSwitchControlEnabled
            {
                return true
            }
            if let focused = window.firstResponder as? NSView,
                focused.isDescendant(of: chrome)
            {
                return true
            }
            let mouse = window.mouseLocationOutsideOfEventStream
            let chromePoint = chrome.convert(mouse, from: nil)
            if chrome.subviews.contains(where: {
                !$0.isHidden && $0.frame.contains(chromePoint)
            }) {
                return true
            }
            // Reserve a conservative native transport area without inspecting AVKit's
            // private descendants. A held drag also protects scrubbing outside this area.
            if let playerView = activePage?.videoView?.playerView {
                let point = playerView.convert(mouse, from: nil)
                let distanceFromBottom =
                    playerView.isFlipped
                    ? playerView.bounds.maxY - point.y : point.y - playerView.bounds.minY
                if playerView.bounds.contains(point), distanceFromBottom < 96 { return true }
            }
            return false
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let interactionTrackingArea { removeTrackingArea(interactionTrackingArea) }
            let area = NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil)
            interactionTrackingArea = area
            addTrackingArea(area)
        }

        private func installInteractionMonitor() {
            guard interactionMonitor == nil else { return }
            interactionMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [
                    .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                    .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                    .otherMouseDown, .otherMouseUp, .otherMouseDragged,
                    .mouseMoved, .scrollWheel, .keyDown,
                ]
            ) { [weak self] event in
                let consumed = MainActor.assumeIsolated {
                    guard let self else { return false }
                    return self.observeInteraction(event) == nil
                }
                return consumed ? nil : event
            }
        }

        private func observeInteraction(_ event: NSEvent) -> NSEvent? {
            guard !isInvalidated, !isDismissing, let window, event.window === window else {
                return event
            }
            switch event.type {
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                let suppress = suppressedMouseButton == event.buttonNumber
                suppressedMouseButton = nil
                scheduleChromeHide()
                return suppress ? nil : event
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                noteInteraction()
                return suppressedMouseButton == event.buttonNumber ? nil : event
            case .keyDown:
                keyboardInteraction = true
                noteInteraction()
                return event
            default:
                break
            }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return event }
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                let playerView = activePage?.videoView?.playerView
                let revealOnly =
                    chromeIsHidden
                    && playerView.map {
                        $0.bounds.contains($0.convert(event.locationInWindow, from: nil))
                    } == true
                keyboardInteraction = false
                noteInteraction()
                if revealOnly {
                    // Consume the complete first click, not just mouseDown, so AVKit
                    // cannot interpret the reveal as play/pause or a scrub.
                    suppressedMouseButton = event.buttonNumber
                    return nil
                }
            case .mouseMoved, .scrollWheel:
                noteInteraction()
            default:
                break
            }
            return event
        }

        @objc private func menuTrackingBegan() {
            guard window != nil, !isInvalidated, !isDismissing else { return }
            menuIsTracking = true
            noteInteraction()
        }

        @objc private func menuTrackingEnded() {
            menuIsTracking = false
            scheduleChromeHide()
        }

        override func layout() {
            super.layout()
            guard !isInvalidated else { return }
            backdrop.frame = bounds
            chrome.frame = bounds
            // The overlay extends under the title bar; leave the native window controls their own row.
            var headerTop: CGFloat = 16
            if let trafficLight = window?.standardWindowButton(.closeButton),
                !trafficLight.isHiddenOrHasHiddenAncestor
            {
                headerTop = max(
                    headerTop, convert(trafficLight.bounds, from: trafficLight).maxY + 12)
            }
            let headerBottom = headerTop + 48
            if let onHeaderLayout, reportedHeaderBottom != headerBottom {
                reportedHeaderBottom = headerBottom
                DispatchQueue.main.async { onHeaderLayout(headerBottom) }
            }
            let mediaTop = headerBottom + 12 + playbackClearance
            viewport.frame = CGRect(
                x: 16, y: mediaTop, width: max(1, bounds.width - 32),
                height: max(1, bounds.height - mediaTop - 68))
            // The native viewer keeps AppKit controls for its native focus and menus,
            // but uses the same header diameter as the SwiftUI controls.
            let controlSize = CircularHeaderIcon.diameter
            let controlY = headerTop + (48 - controlSize) / 2
            let trailingX = max(72, bounds.width - 16 - controlSize)
            closeButton.frame = CGRect(x: 16, y: controlY, width: controlSize, height: controlSize)
            moreButton.frame = CGRect(
                x: trailingX, y: controlY, width: controlSize, height: controlSize)
            loopButton.frame = CGRect(
                x: max(72, trailingX - controlSize - 8), y: controlY,
                width: controlSize, height: controlSize)
            let headerWidth = min(360, max(0, bounds.width - 248))
            headerBackground.frame = CGRect(
                x: (bounds.width - headerWidth) / 2, y: headerTop, width: headerWidth, height: 48)
            headerContent.frame = headerBackground.bounds
            // The transparent content view is unflipped: the title is the upper row.
            titleLabel.frame = CGRect(
                x: 12, y: gallery.sentAt == nil ? 14 : 25,
                width: max(0, headerWidth - 24), height: 20)
            timeLabel.frame = CGRect(x: 12, y: 7, width: max(0, headerWidth - 24), height: 16)
            countLabel.frame = CGRect(
                x: 64, y: max(76, bounds.height - 60), width: max(0, bounds.width - 128), height: 20
            )
            previousButton.frame = CGRect(x: 16, y: bounds.midY - 20, width: 40, height: 40)
            nextButton.frame = CGRect(
                x: max(16, bounds.width - 56), y: bounds.midY - 20, width: 40, height: 40)
            if #available(macOS 26, *) {
                for surface in buttonGlassSurfaces {
                    surface.glass.frame = surface.button.frame
                    (surface.glass as? NSGlassEffectView)?.cornerRadius =
                        surface.button.bounds.width / 2
                }
            } else {
                for button in [closeButton, moreButton, loopButton] {
                    button.layer?.cornerRadius = controlSize / 2
                }
            }
            fileNameLabel.frame = CGRect(
                x: 32, y: max(64, bounds.height - 37), width: max(0, bounds.width - 64), height: 20)
            let toastWidth = min(480, max(24, bounds.width - 48))
            let textHeight =
                toastLabel.cell?.cellSize(
                    forBounds: CGRect(x: 0, y: 0, width: toastWidth - 24, height: 1000)
                ).height ?? 20
            toastBackground.frame = CGRect(
                x: (bounds.width - toastWidth) / 2, y: max(76, bounds.height - 88 - textHeight),
                width: toastWidth, height: textHeight + 24)
            toastLabel.frame = CGRect(x: 12, y: 12, width: toastWidth - 24, height: textHeight)
            placePages(animated: false)
        }

        private func placePages(animated: Bool) {
            for (index, page) in pages {
                let frame = CGRect(
                    x: CGFloat(index - selectedIndex) * pageStride + displayOffset.x,
                    y: displayOffset.y, width: viewport.bounds.width, height: viewport.bounds.height
                )
                if animated { page.animator().frame = frame } else { page.frame = frame }
            }
        }

        // Events belong only to this overlay. Native buttons retain their hit targets;
        // all image/clip descendants route through one directional gesture owner.
        // The active video's AVPlayerView receives mouse events so its native inline
        // controls work (mouse-drag paging/dismissal is therefore unavailable over the
        // video rect, but remains in its letterbox space). Trackpad scroll, swipe and
        // magnify gestures still come here so swipe paging and swipe-down dismissal work
        // over a video too.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let hit = super.hitTest(point) else { return nil }
            if let playerView = activePage?.videoView?.playerView, hit.isDescendant(of: playerView)
            {
                switch NSApp.currentEvent?.type {
                case .scrollWheel, .swipe, .magnify, .smartMagnify, .rotate, .beginGesture,
                    .endGesture, .gesture:
                    return self
                default:
                    return hit
                }
            }
            var candidate: NSView? = hit
            while let view = candidate, view !== self {
                if let button = view as? NSButton { return button }
                candidate = view.superview
            }
            return self
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func keyDown(with event: NSEvent) {
            if handleKey(event) { return }
            if event.keyCode == 48 {
                if event.modifierFlags.contains(.shift) {
                    window?.selectPreviousKeyView(self)
                } else {
                    window?.selectNextKeyView(self)
                }
                return
            }
            super.keyDown(with: event)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.window === window,
                window?.firstResponder === self
                    || (window?.firstResponder as? NSView)?.isDescendant(of: self) == true
            else {
                return super.performKeyEquivalent(with: event)
            }
            return handleKey(event) || super.performKeyEquivalent(with: event)
        }

        // Arrow keys and Escape are claimed here (also through `performKeyEquivalent`, which
        // runs before a focused AVPlayerView's own frame-step/seek handling) so they keep
        // paging and dismissing on video pages. Space toggles the active video only while
        // focus is on the viewer or its player, leaving Space to activate focused buttons.
        private func handleKey(_ event: NSEvent) -> Bool {
            keyboardInteraction = true
            noteInteraction()
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                return false
            }
            switch event.keyCode {
            case 53: dismiss(downward: false)
            case 123: changePage(by: -1)
            case 124: changePage(by: 1)
            case 49:
                guard acceptsInteraction, let page = activePage, let video = page.videoView,
                    let responder = window?.firstResponder,
                    responder === self
                        || (responder as? NSView)?.isDescendant(of: video.playerView) == true
                else { return false }
                page.togglePlayback()
            default: return false
            }
            return true
        }

        override func cancelOperation(_ sender: Any?) { dismiss(downward: false) }
        @objc private func close() { dismiss(downward: false) }
        @objc private func previousImage() { changePage(by: -1) }
        @objc private func nextImage() { changePage(by: 1) }

        private var canCopyImage: Bool {
            acceptsInteraction && !didDismiss && window != nil && mediaActionTask == nil
                && gallery.items[selectedIndex].state == .available
                && !gallery.items[selectedIndex].isVideo
        }

        // AppKit's responder action is needed for the system Edit > Copy command and
        // focused native descendants; a SwiftUI shortcut cannot supply this chain here.
        // Keep the action present even when disabled so it cannot copy text behind us.
        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            if menuItem.action == #selector(copy(_:)) { return canCopyImage }
            return true
        }

        @objc func copy(_ sender: Any?) {
            guard canCopyImage else { return }
            let item = gallery.items[selectedIndex]
            noteInteraction()
            mediaActionTask = Task { [weak self, mediaContext] in
                do {
                    let export = try await ImageDetailImageExport.prepare(
                        from: item, mediaContext: mediaContext)
                    guard !Task.isCancelled, let self, !self.isInvalidated,
                        !self.isDismissing, self.window != nil,
                        self.gallery.items[self.selectedIndex] == item
                    else { return }
                    try export.copyToPasteboard()
                    self.mediaActionTask = nil
                    self.updateControls()
                    self.showExportToast(AppLanguage.localized("Copied"))
                } catch {
                    guard !Task.isCancelled, let self, !self.isInvalidated,
                        !self.isDismissing, self.window != nil,
                        self.gallery.items[self.selectedIndex] == item
                    else { return }
                    self.mediaActionTask = nil
                    self.updateControls()
                    guard !(error is CancellationError) else { return }
                    self.showExportToast(error.localizedDescription)
                }
            }
            updateControls()
        }

        @objc private func showImageMenu() {
            guard acceptsInteraction, mediaActionTask == nil,
                gallery.items[selectedIndex].state == .available
            else {
                return
            }
            let menu = NSMenu()
            menuIsTracking = true
            noteInteraction()
            defer {
                menuIsTracking = false
                scheduleChromeHide()
            }
            if activePage?.videoView != nil {
                let loop = NSMenuItem(
                    title: AppLanguage.localized("Loop"), action: #selector(toggleLoop),
                    keyEquivalent: "")
                loop.target = self
                loop.state = loopEnabled ? .on : .off
                menu.addItem(loop)
                menu.addItem(.separator())
            }
            let copyItem = NSMenuItem(
                title: AppLanguage.localized("Copy"), action: #selector(copy(_:)),
                keyEquivalent: "c")
            copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            copyItem.target = self
            menu.addItem(copyItem)
            if activePage?.displayedImage != nil || activePage?.videoView?.fileLease != nil {
                let share = NSMenuItem(
                    title: AppLanguage.localized("Share"), action: #selector(shareMedia),
                    keyEquivalent: "")
                share.image = NSImage(
                    systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
                share.target = self
                menu.addItem(share)
            }
            let save = NSMenuItem(
                title: gallery.items[selectedIndex].isVideo
                    ? AppLanguage.localized("Save Video") : AppLanguage.localized("Save Image"),
                action: #selector(saveMedia), keyEquivalent: "")
            save.image = NSImage(
                systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
            save.target = self
            menu.addItem(save)
            menu.popUp(
                positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY), in: moreButton)
        }

        // This menu and its anchor belong to the AppKit viewer. ShareLink cannot
        // present a picker from an NSMenuItem or position it on the viewer button.
        @objc private func shareMedia() {
            guard acceptsInteraction, gallery.items[selectedIndex].state == .available else {
                return
            }
            let content: Any
            if let video = activePage?.videoView?.fileLease {
                content = video.url
            } else if let image = activePage?.displayedImage {
                content = image
            } else {
                return
            }
            NSSharingServicePicker(items: [content]).show(
                relativeTo: moreButton.bounds, of: moreButton, preferredEdge: .minY)
        }

        @objc private func saveMedia() {
            guard acceptsInteraction, mediaActionTask == nil else { return }
            let item = gallery.items[selectedIndex]
            guard item.state == .available else { return }
            mediaActionTask = Task { [weak self, mediaContext] in
                do {
                    let saved = try await ImageDetailSave.save(item, mediaContext: mediaContext)
                    guard !Task.isCancelled, let self, !self.isInvalidated else { return }
                    if saved {
                        self.showExportToast(AppLanguage.localized("Saved \(item.fileName)"))
                    }
                    self.mediaActionTask = nil
                    self.updateControls()
                } catch {
                    guard !Task.isCancelled, let self, !self.isInvalidated else { return }
                    self.mediaActionTask = nil
                    self.updateControls()
                    guard !(error is CancellationError) else { return }
                    self.showExportToast(error.localizedDescription)
                }
            }
            updateControls()
        }

        private func showExportToast(_ message: String) {
            guard !isInvalidated, !isDismissing else { return }
            toastDismissTask?.cancel()
            toastLabel.stringValue = message
            toastBackground.isHidden = false
            needsLayout = true
            NSAccessibility.post(
                element: toastLabel, notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ])
            toastDismissTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.toastBackground.isHidden = true
                self?.toastDismissTask = nil
            }
        }

        override func magnify(with event: NSEvent) {
            guard acceptsInteraction, let page = activePage, page.hasImage else { return }
            if !isMagnifying {
                resetDrag()
                displayOffset = .zero
                placePages(animated: false)
                backdrop.alphaValue = 1
                chrome.alphaValue = 1
                isMagnifying = true
            }
            page.scrollView.magnify(with: event)
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                isMagnifying = false
            }
            updateControls()
        }

        override func smartMagnify(with event: NSEvent) {
            guard acceptsInteraction, !isMagnifying else { return }
            activePage?.toggleZoom(at: event.locationInWindow, reduceMotion: reduceMotion)
            updateControls()
        }

        override func scrollWheel(with event: NSEvent) {
            guard acceptsInteraction, !isMagnifying, let page = activePage else { return }
            if event.phase.contains(.mayBegin) { return }
            if event.phase.contains(.began) {
                resetDrag()
                scrollPansImage = !page.isAtFit
            }
            if !page.isAtFit || scrollPansImage {
                scrollPansImage = true
                page.scrollView.scrollWheel(with: event)
                if event.momentumPhase.contains(.ended)
                    || (event.phase.isEmpty && event.momentumPhase.isEmpty)
                {
                    scrollPansImage = false
                }
                return
            }
            // The gesture commits on finger lift. Its inertial tail must never page
            // a second image or turn a just-finished horizontal swipe into dismissal.
            guard event.momentumPhase.isEmpty else { return }
            if event.phase.contains(.cancelled) {
                finishDrag(cancelled: true)
                return
            }
            if event.phase.contains(.ended) {
                if event.timestamp - lastTimestamp > 0.12 { velocity = .zero }
                finishDrag(cancelled: false)
                return
            }
            guard event.hasPreciseScrollingDeltas else { return }
            updateDrag(
                delta: CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY),
                timestamp: event.timestamp)
            if event.phase.isEmpty {
                wheelEndTask?.cancel()
                wheelEndTask = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    self?.finishDrag(cancelled: false)
                }
            }
        }

        override func swipe(with event: NSEvent) {
            guard acceptsInteraction, !isMagnifying, activePage?.isAtFit == true else { return }
            if abs(event.deltaX) > abs(event.deltaY), event.deltaX != 0 {
                changePage(by: event.deltaX > 0 ? -1 : 1)
            } else if event.deltaY > 0 {
                dismiss(downward: true)
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard acceptsInteraction, !isMagnifying else { return }
            window?.makeFirstResponder(self)
            resetDrag()
            if event.clickCount == 2 {
                activePage?.toggleZoom(at: event.locationInWindow, reduceMotion: reduceMotion)
                updateControls()
                return
            }
            dragAxis = activePage?.isAtFit == false ? .pan : .undecided
            lastMousePoint = convert(event.locationInWindow, from: nil)
            lastTimestamp = event.timestamp
        }

        override func mouseDragged(with event: NSEvent) {
            guard acceptsInteraction, let last = lastMousePoint else { return }
            let point = convert(event.locationInWindow, from: nil)
            lastMousePoint = point
            let delta = CGPoint(x: point.x - last.x, y: point.y - last.y)
            if dragAxis == .pan {
                activePage?.pan(by: delta)
            } else {
                updateDrag(delta: delta, timestamp: event.timestamp)
            }
        }

        override func mouseUp(with event: NSEvent) {
            guard lastMousePoint != nil else { return }
            if event.timestamp - lastTimestamp > 0.12 { velocity = .zero }
            lastMousePoint = nil
            if dragAxis == .pan { resetDrag() } else { finishDrag(cancelled: false) }
        }

        private func resetDrag() {
            wheelEndTask?.cancel()
            wheelEndTask = nil
            dragAxis = .undecided
            translation = .zero
            velocity = .zero
            lastTimestamp = 0
            lastMousePoint = nil
        }

        private func updateDrag(delta: CGPoint, timestamp: TimeInterval) {
            guard activePage?.isAtFit == true else { return }
            translation.x += delta.x
            translation.y += delta.y
            if lastTimestamp > 0 {
                let interval = max(1.0 / 240, timestamp - lastTimestamp)
                velocity = CGPoint(x: delta.x / interval, y: delta.y / interval)
            }
            lastTimestamp = timestamp
            if dragAxis == .undecided, max(abs(translation.x), abs(translation.y)) > 7 {
                dragAxis = abs(translation.x) > abs(translation.y) ? .horizontal : .vertical
            }
            switch dragAxis {
            case .horizontal:
                let beyondEnd =
                    (translation.x > 0 && selectedIndex == 0)
                    || (translation.x < 0 && selectedIndex == gallery.items.count - 1)
                displayOffset = CGPoint(x: translation.x * (beyondEnd ? 0.22 : 1), y: 0)
            case .vertical:
                displayOffset = CGPoint(
                    x: 0, y: translation.y >= 0 ? translation.y : translation.y * 0.15)
            case .undecided, .pan: return
            }
            placePages(animated: false)
            let progress = min(1, max(0, displayOffset.y) / max(1, bounds.height * 0.65))
            backdrop.alphaValue = 1 - progress * 0.85
            chrome.alphaValue = 1 - progress
        }

        private func finishDrag(cancelled: Bool) {
            guard acceptsInteraction else {
                resetDrag()
                return
            }
            let axis = dragAxis
            let distance = translation
            let speed = velocity
            resetDrag()
            guard axis != .undecided, axis != .pan else { return }
            if !cancelled, activePage?.isAtFit == true {
                if axis == .horizontal,
                    abs(distance.x) > min(180, viewport.bounds.width * 0.22)
                        || (abs(distance.x) > 35 && abs(speed.x) > 650 && distance.x * speed.x > 0)
                {
                    let direction = distance.x < 0 ? 1 : -1
                    if gallery.items.indices.contains(selectedIndex + direction) {
                        changePage(by: direction)
                        return
                    }
                }
                if axis == .vertical,
                    distance.y > min(180, viewport.bounds.height * 0.22)
                        || (distance.y > 45 && speed.y > 750)
                {
                    dismiss(downward: true)
                    return
                }
            }
            settle(offset: .zero) {}
        }

        private func changePage(by direction: Int) {
            guard acceptsInteraction, !isMagnifying, activePage?.isAtFit == true,
                gallery.items.indices.contains(selectedIndex + direction)
            else { return }
            resetDrag()
            noteInteraction()
            mediaActionTask?.cancel()
            mediaActionTask = nil
            activePage?.setActive(false, reduceMotion: reduceMotion)
            window?.makeFirstResponder(self)
            settle(offset: CGPoint(x: -CGFloat(direction) * pageStride, y: 0)) { [weak self] in
                guard let self else { return }
                self.selectedIndex += direction
                self.displayOffset = .zero
                self.refreshPages()
                NSAccessibility.post(element: self.countLabel, notification: .valueChanged)
            }
        }

        private func settle(offset: CGPoint, completion: @escaping @MainActor () -> Void) {
            isTransitioning = true
            animationGeneration += 1
            let generation = animationGeneration
            displayOffset = offset
            updateControls()
            let finish = { [weak self] in
                guard let self, !self.isInvalidated, !self.isDismissing,
                    self.animationGeneration == generation
                else { return }
                self.isTransitioning = false
                completion()
                self.updateControls()
            }
            if reduceMotion {
                placePages(animated: false)
                backdrop.alphaValue = 1
                chrome.alphaValue = 1
                finish()
            } else {
                NSAnimationContext.runAnimationGroup(
                    { animation in
                        animation.duration = 0.2
                        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        self.placePages(animated: true)
                        self.backdrop.animator().alphaValue = 1
                        self.chrome.animator().alphaValue = 1
                    }, completionHandler: { MainActor.assumeIsolated { finish() } })
            }
        }

        private func dismiss(downward: Bool) {
            guard !isDismissing, !isInvalidated else { return }
            isDismissing = true
            mediaActionTask?.cancel()
            mediaActionTask = nil
            chromeHideTask?.cancel()
            chromeHideTask = nil
            animationGeneration += 1
            resetDrag()
            for page in pages.values { page.setActive(false, reduceMotion: reduceMotion) }
            updateControls()
            let finish = { [weak self] in
                guard let self, !self.isInvalidated, !self.didDismiss else { return }
                self.didDismiss = true
                self.restoreFocus()
                self.onDismiss()
            }
            if reduceMotion {
                finish()
            } else {
                if downward {
                    displayOffset.y = max(bounds.height, displayOffset.y + bounds.height * 0.35)
                }
                NSAnimationContext.runAnimationGroup(
                    { animation in
                        animation.duration = 0.18
                        animation.timingFunction = CAMediaTimingFunction(name: .easeIn)
                        self.placePages(animated: true)
                        self.animator().alphaValue = 0
                    }, completionHandler: { MainActor.assumeIsolated { finish() } })
            }
        }
    }

    @MainActor
    private final class MessageImageDetailMacPage: NSView {
        let scrollView = NSScrollView()
        let retryButton = NSButton(title: AppLanguage.localized("Retry"), target: nil, action: nil)
        var onZoomChanged: (() -> Void)?
        var onRetry: (() -> Void)?
        /// Present only for video items; those pages never magnify and never load an image.
        let videoView: ImageDetailMacVideoView?

        private let item: MessageImageItem
        private let mediaContext: AppMediaContext?
        private var userInitiated: Bool
        private let loader = ImageDetailImageLoader()
        private let imageDocument = MessageImageDetailMacDocument()
        private let progress = NSProgressIndicator()
        private let statusLabel = NSTextField(labelWithString: "")
        private var subscription: AnyCancellable?
        private var magnificationObservation: NSKeyValueObservation?
        private(set) var displayedImage: NSImage?
        private var isActive = false
        private var reduceMotion = false
        private var lastViewportSize = CGSize.zero
        private var lastImageSize = CGSize.zero

        var isAtFit: Bool { scrollView.magnification <= 1.01 }
        var hasImage: Bool { displayedImage != nil }
        override var isFlipped: Bool { true }

        init(item: MessageImageItem, mediaContext: AppMediaContext?, userInitiated: Bool) {
            self.item = item
            self.mediaContext = mediaContext
            self.userInitiated = userInitiated
            videoView =
                item.isVideo && item.state == .available
                ? ImageDetailMacVideoView(
                    url: item.url, pixelSize: item.pixelSize, mediaContext: mediaContext,
                    userInitiated: userInitiated) : nil
            super.init(frame: .zero)
            setAccessibilityElement(false)
            wantsLayer = true
            layer?.masksToBounds = true
            scrollView.contentView = MessageImageDetailMacClipView()
            scrollView.drawsBackground = false
            scrollView.contentView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.hasHorizontalScroller = false
            scrollView.hasVerticalScroller = false
            scrollView.horizontalScrollElasticity = .none
            scrollView.verticalScrollElasticity = .none
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.allowsMagnification = true
            scrollView.minMagnification = 1
            scrollView.maxMagnification = 8
            scrollView.documentView = imageDocument
            addSubview(scrollView)
            imageDocument.setAccessibilityLabel(item.fileName)
            if let videoView {
                scrollView.isHidden = true
                addSubview(videoView)
            }

            progress.style = .spinning
            progress.isDisplayedWhenStopped = false
            progress.setAccessibilityLabel(
                videoView == nil
                    ? AppLanguage.localized("Loading image")
                    : AppLanguage.localized("Loading video"))
            addSubview(progress)
            statusLabel.textColor = .white
            statusLabel.font = .systemFont(ofSize: 14)
            statusLabel.alignment = .center
            addSubview(statusLabel)
            retryButton.bezelStyle = .rounded
            retryButton.target = self
            retryButton.action = #selector(retry)
            retryButton.setAccessibilityLabel(
                videoView == nil
                    ? AppLanguage.localized("Retry loading image")
                    : AppLanguage.localized("Retry loading video"))
            addSubview(retryButton)
            magnificationObservation = scrollView.observe(\.magnification, options: [.new]) {
                [weak self] _, _ in
                MainActor.assumeIsolated { self?.onZoomChanged?() }
            }
            if let videoView {
                videoView.onStateChanged = { [weak self] in self?.renderVideo($0) }
                renderVideo(videoView.state)
                return
            }
            subscription = Publishers.CombineLatest3(
                loader.$image, loader.$isLoading, loader.$failure
            )
            .sink { [weak self] value in
                self?.render(image: value.0, isLoading: value.1, failure: value.2)
            }
        }

        required init?(coder: NSCoder) { nil }

        func cancel() {
            subscription = nil
            magnificationObservation = nil
            loader.cancel()
            videoView?.stop()
            imageDocument.clear()
            displayedImage = nil
            progress.stopAnimation(nil)
        }

        func setActive(_ active: Bool, reduceMotion: Bool) {
            if item.state == .available, videoView == nil, active != isActive {
                if active {
                    loader.load(item, mediaContext: mediaContext, userInitiated: userInitiated)
                } else {
                    loader.cancel()
                }
            }
            isActive = active
            self.reduceMotion = reduceMotion
            imageDocument.setAnimating(active && !reduceMotion)
            videoView?.setActive(active)
        }

        func togglePlayback() { videoView?.togglePlayback() }

        @objc private func retry() {
            guard item.state == .available else { return }
            onRetry?()
            if let videoView {
                videoView.retry()
            } else {
                userInitiated = true
                loader.load(item, mediaContext: mediaContext, userInitiated: true)
            }
        }

        private func renderVideo(_ state: ImageDetailMacVideoView.State) {
            // Full-video byte progress belongs to the native video view; this spinner is
            // exclusively for the image loader and must not imply poster/file progress.
            progress.stopAnimation(nil)
            progress.isHidden = true
            statusLabel.stringValue = AppLanguage.localized(
                state == .notDownloaded ? "Media not downloaded" : "This video can’t be played")
            retryButton.title = AppLanguage.localized(
                state == .notDownloaded ? "Download" : "Retry")
            let showFailure = state == .failed || state == .notDownloaded
            statusLabel.isHidden = !showFailure
            retryButton.isHidden = !showFailure
            onZoomChanged?()
        }

        private func render(
            image: NSImage?, isLoading: Bool, failure: ImageDetailImageLoader.Failure?
        ) {
            guard item.state == .available else {
                progress.stopAnimation(nil)
                progress.isHidden = true
                scrollView.isHidden = true
                statusLabel.stringValue = AppLanguage.localized("Attachment unavailable")
                statusLabel.isHidden = false
                retryButton.isHidden = true
                return
            }
            if displayedImage !== image {
                displayedImage = image
                imageDocument.setImage(image)
                imageDocument.setAnimating(isActive && !reduceMotion)
                needsLayout = true
            }
            if isLoading { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
            progress.isHidden = !isLoading || image != nil
            statusLabel.stringValue = AppLanguage.localized(
                failure == .notDownloaded ? "Media not downloaded" : "Unable to load image")
            statusLabel.isHidden = failure == nil || image != nil
            retryButton.title = AppLanguage.localized(
                failure == .notDownloaded ? "Download" : "Retry")
            retryButton.isHidden = failure == nil
            onZoomChanged?()
        }

        override func layout() {
            super.layout()
            let candidate = displayedImage?.size ?? item.pixelSize ?? CGSize(width: 1, height: 1)
            let imageSize =
                candidate.width > 0 && candidate.height > 0
                    && candidate.width.isFinite && candidate.height.isFinite
                ? candidate : CGSize(width: 1, height: 1)
            if bounds.size != lastViewportSize || imageSize != lastImageSize {
                let oldSize = imageDocument.frame.size
                let clip = scrollView.contentView
                let center = CGPoint(
                    x: oldSize.width > 0 ? clip.bounds.midX / oldSize.width : 0.5,
                    y: oldSize.height > 0 ? clip.bounds.midY / oldSize.height : 0.5)
                scrollView.frame = bounds
                videoView?.frame = bounds
                let scale = min(
                    max(1, bounds.width) / imageSize.width, max(1, bounds.height) / imageSize.height
                )
                imageDocument.frame = CGRect(
                    origin: .zero,
                    size: CGSize(width: imageSize.width * scale, height: imageSize.height * scale))
                let proposed = CGPoint(
                    x: center.x * imageDocument.frame.width - clip.bounds.width / 2,
                    y: center.y * imageDocument.frame.height - clip.bounds.height / 2)
                clip.scroll(
                    to: clip.constrainBoundsRect(CGRect(origin: proposed, size: clip.bounds.size))
                        .origin)
                scrollView.reflectScrolledClipView(clip)
                lastViewportSize = bounds.size
                lastImageSize = imageSize
            }
            progress.frame = CGRect(x: bounds.midX - 16, y: bounds.midY - 48, width: 32, height: 32)
            statusLabel.frame = CGRect(
                x: 12, y: bounds.midY, width: max(0, bounds.width - 24), height: 22)
            retryButton.frame = CGRect(
                x: bounds.midX - 48, y: bounds.midY + 34, width: 96, height: 32)
        }

        func toggleZoom(at windowPoint: CGPoint, reduceMotion: Bool) {
            guard hasImage else { return }
            let point = scrollView.contentView.convert(windowPoint, from: nil)
            let target: CGFloat = isAtFit ? 2.5 : 1
            if reduceMotion {
                scrollView.setMagnification(target, centeredAt: point)
            } else {
                NSAnimationContext.runAnimationGroup { animation in
                    animation.duration = 0.2
                    animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    self.scrollView.animator().setMagnification(target, centeredAt: point)
                }
            }
            onZoomChanged?()
        }

        func pan(by delta: CGPoint) {
            let clip = scrollView.contentView
            let proposed = CGPoint(
                x: clip.bounds.minX - delta.x / scrollView.magnification,
                y: clip.bounds.minY - delta.y / scrollView.magnification)
            clip.scroll(
                to: clip.constrainBoundsRect(CGRect(origin: proposed, size: clip.bounds.size))
                    .origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    private final class MessageImageDetailMacContainer: NSView {
        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            return hit === self ? nil : hit
        }
    }

    private final class MessageImageDetailMacClipView: NSClipView {
        override var isFlipped: Bool { true }

        override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
            guard let documentView else { return super.constrainBoundsRect(proposedBounds) }
            var result = proposedBounds
            let size = documentView.frame.size
            result.origin.x =
                size.width < result.width
                ? (size.width - result.width) / 2
                : min(max(0, result.minX), size.width - result.width)
            result.origin.y =
                size.height < result.height
                ? (size.height - result.height) / 2
                : min(max(0, result.minY), size.height - result.height)
            return result
        }
    }

    @MainActor
    private final class MessageImageDetailMacDocument: NSView {
        private let imageView = NSImageView()
        private var animatedImageView: AnimatedImageView?

        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            imageView.imageScaling = .scaleAxesIndependently
            imageView.animates = false
            imageView.setAccessibilityHidden(true)
            addSubview(imageView)
            setAccessibilityElement(true)
            setAccessibilityRole(.image)
        }

        required init?(coder: NSCoder) { nil }

        func setImage(_ image: NSImage?) {
            clear()
            imageView.image = image
            guard let image else { return }
            let frames = image.kf.frameSource?.frameCount ?? image.kf.imageFrameCount ?? 1
            if frames > 1 {
                let animated = AnimatedImageView(frame: bounds)
                animated.autoPlayAnimatedImage = false
                animated.needsPrescaling = false
                animated.imageScaling = .scaleAxesIndependently
                animated.image = image
                animated.setAccessibilityHidden(true)
                addSubview(animated)
                animatedImageView = animated
            }
        }

        func setAnimating(_ enabled: Bool) {
            imageView.animates = enabled && animatedImageView == nil
            animatedImageView?.isHidden = !enabled
            if enabled {
                animatedImageView?.startAnimating()
            } else {
                animatedImageView?.stopAnimating()
            }
        }

        func clear() {
            imageView.animates = false
            imageView.image = nil
            animatedImageView?.stopAnimating()
            animatedImageView?.image = nil
            animatedImageView?.removeFromSuperview()
            animatedImageView = nil
        }

        override func layout() {
            super.layout()
            imageView.frame = bounds
            animatedImageView?.frame = bounds
        }
    }
#endif
