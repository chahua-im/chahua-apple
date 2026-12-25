#if os(macOS)
    import AppKit
    import Combine
    import SwiftUI

    /// Retained native state controls sit above, rather than inset, the native table.
    @MainActor
    final class TimelineChromeView: NSView {
        private struct Presentation: Equatable {
            let state: ConversationTimelineState
            let hasRows: Bool
            let showsJumpToLatest: Bool
            let unreadMessageCount: Int64
            let unreadMentionCount: Int
            let unreadReactionCount: Int
            let activityJumpInProgress: Bool
            let badgeColor: ConversationUnreadBadgeColor
            let headerInset: CGFloat
            let composerInset: CGFloat
        }

        private enum Operation: Hashable { case initial, reconcile, jump, mention, reaction }
        private weak var model: ConversationTimelineModel?
        private var presentation: Presentation?
        private var viewportSubscription: AnyCancellable?
        private var viewportShowsJumpToLatest = false
        private var tasks: [Operation: Task<Void, Never>] = [:]
        private let initialFailure = TimelineInitialFailurePanel()
        private let emptyHistory = timelineChromeLabel(style: .body)
        private let initialBanner = TimelineBannerView(cornerRadius: 0)
        private let olderEdge = TimelineEdgeView(frame: .zero)
        private let newerEdge = TimelineEdgeView(frame: .zero)
        private let repositionProgress = TimelineLoadingPanel()
        private let repositionFailure = TimelineBannerView(cornerRadius: ChahuaTheme.Radius.small)
        private let historyStatus = TimelineBannerView(cornerRadius: ChahuaTheme.Radius.small)
        // The native table owns this overlay and its hit region; retained AppKit
        // controls avoid a SwiftUI graph refresh on viewport-only changes.
        private let jumpControl = TimelineNativeNavigationControls()
        private var badgeColor = ConversationListPreferences.defaultUnreadBadgeColor
        private(set) var showsTable = false
        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            for child in [
                initialFailure, emptyHistory, initialBanner, olderEdge, newerEdge,
                repositionProgress, repositionFailure, historyStatus,
            ] as [NSView] {
                child.isHidden = true
                addSubview(child)
            }
            emptyHistory.alignment = .center
            addSubview(jumpControl)
            jumpControl.onLatest = { [weak self] in self?.perform(.jump) }
            jumpControl.onMention = { [weak self] in self?.perform(.mention) }
            jumpControl.onReaction = { [weak self] in self?.perform(.reaction) }
            initialFailure.onRetry = { [weak self] in self?.perform(.initial) }
            initialBanner.onAction = { [weak self] in self?.perform(.initial) }
            olderEdge.onRetry = { [weak self] in
                guard let self, let model = self.model else { return }
                switch model.state.olderEdgePresentation {
                case .retryNetworkHistory: self.perform(.reconcile)
                case .retryOlder: model.retryOlder()
                case .none, .loading, .offlineBoundary, .beginning: break
                }
            }
            newerEdge.onRetry = { [weak self] in self?.model?.retryNewer() }
            repositionFailure.onAction = { [weak self] in self?.model?.dismissRepositionFailure() }
            historyStatus.onAction = { [weak self] in self?.perform(.reconcile) }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(model: ConversationTimelineModel, headerInset: CGFloat, composerInset: CGFloat)
        {
            if self.model !== model {
                cancelPendingActions()
                self.model = model
                presentation = nil
                // Coarse model updates still arrive through TimelineViewController's
                // queued refresh. Viewport-only changes must reach just this chrome,
                // using the emitted value because @Published fires before assignment.
                viewportSubscription = model.viewport.$value
                    .removeDuplicates {
                        $0.showsJumpToLatest == $1.showsJumpToLatest
                            && $0.unreadCount == $1.unreadCount
                    }
                    .sink { [weak self, weak model] value in
                        guard let self, let model else { return }
                        self.viewportShowsJumpToLatest = value.showsJumpToLatest
                        guard let presentation = self.presentation else { return }
                        self.update(
                            model: model, headerInset: presentation.headerInset,
                            composerInset: presentation.composerInset)
                    }
            }
            let next = Presentation(
                state: model.state, hasRows: !model.rows.isEmpty,
                showsJumpToLatest: viewportShowsJumpToLatest,
                unreadMessageCount: model.jumpUnreadCount,
                unreadMentionCount: model.unreadMentionJumpCount,
                unreadReactionCount: model.unreadReactionJumpCount,
                activityJumpInProgress: model.activityJumpInProgress,
                badgeColor: badgeColor, headerInset: headerInset, composerInset: composerInset)
            guard presentation != next else { return }
            presentation = next
            let state = next.state
            let isRepositioning: Bool
            if case .repositioning = state.content {
                isRepositioning = true
            } else {
                isRepositioning = false
            }
            showsTable = next.hasRows || state.content == .ready || isRepositioning

            initialFailure.isHidden = showsTable || state.content != .initialLoadFailed
            emptyHistory.isHidden = next.hasRows || state.content != .ready
            emptyHistory.stringValue =
                state.history == .notDownloaded
                ? AppLanguage.localized("No messages downloaded")
                : AppLanguage.localized("No messages yet")
            if showsTable && (state.content == .idle || state.content == .loadingInitial) {
                initialBanner.configure(
                    text: AppLanguage.localized("Loading messages"), action: nil, loading: true)
            } else if showsTable && state.content == .initialLoadFailed {
                initialBanner.configure(
                    text: AppLanguage.localized("Couldn’t load messages."),
                    action: AppLanguage.localized("Try again"), loading: false)
            } else {
                initialBanner.hide()
            }
            switch showsTable ? state.olderEdgePresentation : .none {
            case .none: olderEdge.update(.hidden)
            case .loading: olderEdge.update(.loading)
            case .retryOlder:
                olderEdge.update(
                    .retry(AppLanguage.localized("Couldn’t load older messages — Retry")))
            case .retryNetworkHistory:
                olderEdge.update(.retry(AppLanguage.localized("Couldn’t refresh messages — Retry")))
            case .offlineBoundary:
                olderEdge.update(.label(AppLanguage.localized("Connect to load older messages.")))
            case .beginning:
                olderEdge.update(.hidden)
            }
            switch showsTable ? state.newer : .idle {
            case .idle: newerEdge.update(.hidden)
            case .loading: newerEdge.update(.loading)
            case .failed:
                newerEdge.update(
                    .retry(AppLanguage.localized("Couldn’t load newer messages — Retry")))
            }
            repositionProgress.setLoading(showsTable && isRepositioning)
            if showsTable, state.missingOfflineMessage != nil {
                repositionFailure.configure(
                    text: AppLanguage.localized("Message not available offline"),
                    action: AppLanguage.localized("Dismiss"), loading: false)
            } else if showsTable, let failure = state.repositionFailure {
                repositionFailure.configure(
                    text: failure == .liveEdge
                        ? AppLanguage.localized("Couldn’t load messages.")
                        : AppLanguage.localized("That message isn’t available."),
                    action: AppLanguage.localized("Dismiss"), loading: false
                )
            } else {
                repositionFailure.hide()
            }
            let connectionMessage: String?
            switch state.realtimeStatus {
            case .idle, .connected: connectionMessage = nil
            case .connecting: connectionMessage = AppLanguage.localized("Connecting…")
            case .reconnecting: connectionMessage = AppLanguage.localized("Reconnecting…")
            case .unavailable:
                connectionMessage = AppLanguage.localized("Can’t connect right now. Retrying…")
            }
            if showsTable, state.suppressesSeedHistoryStatus {
                historyStatus.hide()
            } else if showsTable, state.historyConnection == .offline {
                historyStatus.configure(
                    text: state.history == .notDownloaded && next.hasRows
                        ? AppLanguage.localized("Offline · No messages downloaded")
                        : AppLanguage.localized("Offline"),
                    action: AppLanguage.localized("Retry"), loading: false)
            } else if showsTable, state.historyConnection == .refreshing {
                historyStatus.configure(
                    text: AppLanguage.localized("Refreshing messages…"), action: nil, loading: true)
            } else if showsTable, state.reconciliationFailed {
                historyStatus.configure(
                    text: AppLanguage.localized("Couldn’t refresh messages."),
                    action: AppLanguage.localized("Retry"), loading: false)
            } else if showsTable, let connectionMessage {
                historyStatus.configure(text: connectionMessage, action: nil, loading: true)
            } else if showsTable, state.history == .saved || state.history == .verifiedEmpty {
                historyStatus.configure(
                    text: AppLanguage.localized("Saved messages"),
                    action: AppLanguage.localized("Retry"), loading: false)
            } else {
                historyStatus.hide()
            }
            jumpControl.configure(
                showsLatest: next.showsJumpToLatest,
                messages: next.unreadMessageCount, mentions: next.unreadMentionCount,
                reactions: next.unreadReactionCount,
                busy: next.activityJumpInProgress || isRepositioning,
                badgeColor: next.badgeColor)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard let presentation else { return }
            let width = bounds.width
            let height = bounds.height
            // SwiftUI header/pins overlap this full-size native overlay. AppKit
            // controls need their measured inset explicitly, since native layout
            // cannot read the shared SwiftUI overlay's unobscured content area.
            let contentTop = presentation.headerInset
            let contentBottom = max(contentTop, height - presentation.composerInset)
            let contentBounds = NSRect(
                x: 0, y: contentTop, width: width, height: contentBottom - contentTop)
            initialFailure.frame = contentBounds
            emptyHistory.frame = NSRect(x: 0, y: contentBounds.midY - 12, width: width, height: 24)
            var top = contentTop
            if !initialBanner.isHidden {
                initialBanner.frame = NSRect(x: 0, y: top, width: width, height: 36)
                top += 36
            }
            // Status and edge actions remain non-blocking overlays and never change row geometry.
            for banner in [historyStatus, repositionFailure] where !banner.isHidden {
                banner.frame = NSRect(x: 16, y: top, width: max(0, width - 32), height: 36)
                top += 40
            }
            olderEdge.frame = NSRect(x: 0, y: top, width: width, height: 48)
            newerEdge.frame = NSRect(
                x: 0, y: max(contentTop, contentBottom - 48), width: width, height: 48)
            repositionProgress.frame = NSRect(
                x: max(0, (width - 52) / 2),
                y: max(contentTop, contentBounds.midY - 26), width: 52, height: 52)
            if !jumpControl.isHidden {
                let size = jumpControl.fittingSize
                jumpControl.frame = NSRect(
                    x: max(0, width - ChahuaTheme.Spacing.large - size.width),
                    y: max(
                        contentTop,
                        contentBottom - ChahuaTheme.Spacing.large - size.height),
                    width: size.width, height: size.height)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard !isHidden, let hit = super.hitTest(point) else { return nil }
            var candidate: NSView? = hit
            while let current = candidate, current !== self {
                if current is NSButton || current === jumpControl { return hit }
                candidate = current.superview
            }
            // Labels, materials and progress never take selection/scroll hits away
            // from the table, including in non-blocking failure banners.
            return nil
        }

        private func perform(_ operation: Operation) {
            guard tasks[operation] == nil, let model else { return }
            tasks[operation] = Task { [weak self] in
                guard !Task.isCancelled else { return }
                switch operation {
                case .initial: await model.retryInitial()
                case .reconcile: await model.retryNetworkHistory()
                case .jump: await model.jumpTowardLatest()
                case .mention: await model.jumpToNextMention()
                case .reaction: await model.jumpToNextReaction()
                }
                self?.tasks[operation] = nil
            }
        }

        func cancelPendingActions() {
            viewportSubscription?.cancel()
            viewportSubscription = nil
            for task in tasks.values { task.cancel() }
            tasks.removeAll()
        }

        deinit {
            for task in tasks.values { task.cancel() }
        }

        func setBadgeColor(_ badgeColor: ConversationUnreadBadgeColor) {
            self.badgeColor = badgeColor
        }
    }

    @MainActor
    private final class TimelineChromeButton: NSButton {
        var onAction: (() -> Void)?

        init(title: String, symbol: String? = nil) {
            super.init(frame: .zero)
            self.title = title
            isBordered = false
            bezelStyle = .inline
            setButtonType(.momentaryPushIn)
            font = .preferredFont(forTextStyle: .caption1)
            contentTintColor = NSColor(ChahuaTheme.accent)
            target = self
            action = #selector(activate)
            if let symbol {
                image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                imagePosition = .imageOnly
            }
            setAccessibilityLabel(title)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func activate() { if isEnabled { onAction?() } }

        override func resetCursorRects() {
            super.resetCursorRects()
            if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
        }

        var titleWidth: CGFloat {
            ceil(
                (title as NSString).size(withAttributes: [
                    .font: font ?? NSFont.systemFont(ofSize: 12)
                ]).width) + 12
        }
    }

    @MainActor
    private func timelineChromeLabel(_ text: String = "", style: NSFont.TextStyle = .caption1)
        -> NSTextField
    {
        let label = NSTextField(labelWithString: text)
        label.font = .preferredFont(forTextStyle: style)
        label.textColor = .labelColor
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }

    @MainActor
    private func timelineChromeMaterial(cornerRadius: CGFloat) -> NSVisualEffectView {
        let material = NSVisualEffectView()
        material.material = .contentBackground
        material.blendingMode = .withinWindow
        material.state = .followsWindowActiveState
        material.wantsLayer = true
        material.layer?.cornerRadius = cornerRadius
        material.layer?.masksToBounds = true
        return material
    }

    @MainActor
    private final class TimelineLoadingPanel: NSView {
        private let progress = NSProgressIndicator()
        private let material = timelineChromeMaterial(cornerRadius: ChahuaTheme.Radius.medium)
        override var isFlipped: Bool { true }

        init() {
            super.init(frame: .zero)
            addSubview(material)
            progress.style = .spinning
            progress.controlSize = .regular
            progress.isDisplayedWhenStopped = false
            progress.setAccessibilityLabel(AppLanguage.localized("Loading messages"))
            addSubview(progress)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func setLoading(_ loading: Bool) {
            isHidden = !loading
            if loading { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        }

        override func layout() {
            super.layout()
            material.frame = bounds
            let spinnerSize: CGFloat = 20
            let top = max(0, (bounds.height - spinnerSize) / 2)
            progress.frame = NSRect(
                x: max(0, (bounds.width - spinnerSize) / 2), y: top, width: spinnerSize,
                height: spinnerSize)
        }
    }

    @MainActor
    private final class TimelineInitialFailurePanel: NSView {
        var onRetry: (() -> Void)?
        private let image = NSImageView()
        private let title = timelineChromeLabel(
            AppLanguage.localized("Couldn’t load messages"), style: .headline)
        private let detail = timelineChromeLabel(
            AppLanguage.localized("Check your connection and try again."), style: .body)
        private let retry = TimelineChromeButton(title: AppLanguage.localized("Try again"))
        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            image.image = NSImage(
                systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            image.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 34, weight: .regular)
            image.contentTintColor = .labelColor
            image.imageScaling = .scaleProportionallyUpOrDown
            image.setAccessibilityElement(false)
            title.alignment = .center
            detail.alignment = .center
            detail.textColor = NSColor(ChahuaTheme.secondaryText)
            retry.font = .preferredFont(forTextStyle: .body)
            retry.onAction = { [weak self] in self?.onRetry?() }
            for child in [image, title, detail, retry] as [NSView] { addSubview(child) }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            let top = max(0, (bounds.height - 130) / 2)
            let width = max(0, bounds.width - 32)
            image.frame = NSRect(x: max(0, (bounds.width - 36) / 2), y: top, width: 36, height: 36)
            title.frame = NSRect(x: 16, y: top + 44, width: width, height: 20)
            detail.frame = NSRect(x: 16, y: top + 72, width: width, height: 20)
            let buttonWidth = min(width, retry.titleWidth)
            retry.frame = NSRect(
                x: (bounds.width - buttonWidth) / 2, y: top + 100, width: buttonWidth, height: 24)
        }
    }

    @MainActor
    private final class TimelineBannerView: NSView {
        var onAction: (() -> Void)?
        private let background: NSVisualEffectView
        private let label = timelineChromeLabel()
        private let button = TimelineChromeButton(title: "")
        private let progress = NSProgressIndicator()
        private var isLoading = false
        override var isFlipped: Bool { true }

        init(cornerRadius: CGFloat) {
            background = timelineChromeMaterial(cornerRadius: cornerRadius)
            super.init(frame: .zero)
            progress.style = .spinning
            progress.controlSize = .small
            progress.isDisplayedWhenStopped = false
            addSubview(background)
            addSubview(label)
            addSubview(button)
            addSubview(progress)
            button.onAction = { [weak self] in self?.onAction?() }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(text: String, action: String?, loading: Bool) {
            isHidden = false
            label.stringValue = text
            label.alignment = loading ? .center : .left
            isLoading = loading
            button.isHidden = action == nil
            button.title = action ?? ""
            button.setAccessibilityLabel(action)
            progress.isHidden = !loading
            progress.setAccessibilityLabel(loading ? text : nil)
            if loading { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
            needsLayout = true
        }

        func hide() {
            isHidden = true
            progress.stopAnimation(nil)
        }

        override func layout() {
            super.layout()
            background.frame = bounds
            if isLoading {
                let labelWidth = min(
                    max(0, bounds.width - 48),
                    ceil(
                        (label.stringValue as NSString).size(withAttributes: [
                            .font: label.font ?? NSFont.systemFont(ofSize: 12)
                        ]).width) + 4)
                let left = max(8, (bounds.width - labelWidth - 24) / 2)
                progress.frame = NSRect(x: left, y: (bounds.height - 16) / 2, width: 16, height: 16)
                label.frame = NSRect(
                    x: left + 24, y: (bounds.height - 18) / 2, width: labelWidth, height: 18)
            } else {
                let buttonWidth = min(max(0, bounds.width - 16), button.titleWidth)
                button.frame = NSRect(
                    x: max(8, bounds.width - 8 - buttonWidth), y: (bounds.height - 22) / 2,
                    width: buttonWidth, height: 22)
                label.frame = NSRect(
                    x: 8, y: (bounds.height - 18) / 2, width: max(0, button.frame.minX - 16),
                    height: 18)
            }
        }
    }

    @MainActor
    private final class TimelineEdgeView: NSView {
        enum Content {
            case hidden
            case loading
            case retry(String)
            case label(String)
        }

        var onRetry: (() -> Void)?
        private let progress = NSProgressIndicator()
        private let retry = TimelineChromeButton(title: "")
        private let label = timelineChromeLabel()
        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            progress.style = .spinning
            progress.controlSize = .small
            progress.isDisplayedWhenStopped = false
            progress.setAccessibilityLabel(AppLanguage.localized("Loading messages"))
            retry.font = .preferredFont(forTextStyle: .body)
            retry.onAction = { [weak self] in self?.onRetry?() }
            label.textColor = .secondaryLabelColor
            label.alignment = .center
            addSubview(progress)
            addSubview(retry)
            addSubview(label)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(_ content: Content) {
            isHidden = false
            progress.isHidden = true
            retry.isHidden = true
            label.isHidden = true
            progress.stopAnimation(nil)
            switch content {
            case .hidden:
                isHidden = true
            case .loading:
                progress.isHidden = false
                progress.startAnimation(nil)
            case .retry(let title):
                retry.isHidden = false
                retry.title = title
                retry.setAccessibilityLabel(title)
            case .label(let text):
                label.isHidden = false
                label.stringValue = text
            }
            needsLayout = true
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard !isHidden, !retry.isHidden else { return nil }
            return super.hitTest(point)
        }

        override func layout() {
            super.layout()
            progress.frame = NSRect(
                x: max(0, (bounds.width - 16) / 2), y: 16, width: 16, height: 16)
            let width = min(max(0, bounds.width - 32), retry.titleWidth)
            retry.frame = NSRect(x: (bounds.width - width) / 2, y: 12, width: width, height: 24)
            label.frame = NSRect(x: 16, y: 12, width: max(0, bounds.width - 32), height: 24)
        }
    }

#endif
