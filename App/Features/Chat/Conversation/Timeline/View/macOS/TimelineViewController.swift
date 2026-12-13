#if os(macOS)
    import AppKit
    import Combine
    import SwiftUI

    /// Per-row NSHostingView layout and AttributeGraph work made timeline scrolling
    /// expensive. Keep the table, state panels, navigation controls, and interaction
    /// preview native above the cached-geometry table.
    @MainActor
    final class TimelineViewController: NSViewController {
        private let model: ConversationTimelineModel
        private let tableController: TimelineTableViewController
        private let chromeView = TimelineChromeView()
        private let interactionController: TimelineInteractionController
        private var displayScheduler: TimelineDisplayScheduler?
        private var subscriptions = Set<AnyCancellable>()
        private var initialLoadTask: Task<Void, Never>?
        private var didRequestInitialLoad = false
        private var isTornDown = false
        private var headerInset: CGFloat = 0
        private var composerInset: CGFloat = 0
        private var colorScheme: ColorScheme = .light

        init(model: ConversationTimelineModel) {
            self.model = model
            tableController = TimelineTableViewController(model: model)
            interactionController = TimelineInteractionController(model: model)
            super.init(nibName: nil, bundle: nil)
            interactionController.onRoutedActionsChanged = { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.tableController.actions = self.interactionController.routedActions
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func loadView() {
            let surface = TimelineSurfaceView()
            surface.windowDidChange = { [weak self] in self?.surfaceWindowDidChange() }
            view = surface
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            applyAppearance()
            addChild(tableController)
            view.addSubview(tableController.view)
            view.addSubview(chromeView)
            interactionController.timelineView = view
            // Never share this replaceable transaction slot with table layout work.
            displayScheduler = TimelineDisplayScheduler(view: view)
            // Activity counts can change without a timeline snapshot or row update.
            // Coalesce all published changes onto the next display turn.
            model.objectWillChange.sink { [weak self] _ in self?.requestRefresh() }
                .store(in: &subscriptions)
            model.updates.sink { [weak self] _ in self?.requestRefresh() }.store(in: &subscriptions)
            let notifications = NotificationCenter.default
            notifications.addObserver(
                self, selector: #selector(windowGeometryChanged(_:)),
                name: NSWindow.didMoveNotification, object: nil)
            notifications.addObserver(
                self, selector: #selector(windowGeometryChanged(_:)),
                name: NSWindow.didResizeNotification, object: nil)
            notifications.addObserver(
                self, selector: #selector(windowGeometryChanged(_:)),
                name: NSWindow.didChangeBackingPropertiesNotification, object: nil)
            for name in [
                NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification, NSWindow.didEndSheetNotification,
            ] {
                notifications.addObserver(
                    self, selector: #selector(readWindowChanged(_:)), name: name, object: nil)
            }
            refreshSurface()
        }

        func configure(
            actions: TimelineBubbleActions,
            interactionContext: MessageInteractionContext,
            mediaContext: AppMediaContext?,
            colorScheme: ColorScheme,
            messageTextSize: Int,
            appLanguage: String,
            showAllAvatars: Bool,
            showDmDetails: Bool,
            unreadBadgeColor: ConversationUnreadBadgeColor,
            headerInset: CGFloat,
            scrollHeaderInset: CGFloat,
            composerInset: CGFloat,
            isSplitResizing: Bool,
            isWideChatLayout: Bool
        ) {
            guard !isTornDown else { return }
            self.headerInset = headerInset
            self.composerInset = composerInset
            let appearanceChanged = self.colorScheme != colorScheme
            self.colorScheme = colorScheme
            tableController.isSplitResizing = isSplitResizing
            tableController.mediaContext = mediaContext
            tableController.colorScheme = colorScheme
            tableController.messageTextSize = messageTextSize
            tableController.appLanguage = appLanguage
            tableController.showAllAvatars = showAllAvatars
            tableController.showDmDetails = showDmDetails
            tableController.isWideChatLayout = isWideChatLayout
            tableController.headerInset = scrollHeaderInset
            tableController.visibleHeaderInset =
                scrollHeaderInset == headerInset ? nil : headerInset
            tableController.composerInset = composerInset
            interactionController.configure(actions: actions, context: interactionContext)
            tableController.actions = interactionController.routedActions
            chromeView.setBadgeColor(unreadBadgeColor)
            if isViewLoaded {
                if appearanceChanged { applyAppearance() }
                requestRefresh()
            }
        }

        func configureVoiceViewport(_ target: VoiceTimelineTarget?, headerInset: CGFloat?) {
            tableController.configureVoiceViewport(target, headerInset: headerInset)
        }

        func loadInitialIfNeeded(position: TimelineInitialPosition) {
            guard !isTornDown, !didRequestInitialLoad else { return }
            didRequestInitialLoad = true
            // ChatDetail opts out and keeps ownership of model.open(position:).
            // Cancel only our awaiter on teardown, never close a feature-owned model.
            let model = model
            initialLoadTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                await model.loadInitial(position: position)
                self?.initialLoadTask = nil
            }
        }

        override func viewDidLayout() {
            super.viewDidLayout()
            tableController.view.frame = view.bounds
            chromeView.frame = view.bounds
            requestRefresh()
        }

        override func viewDidAppear() {
            super.viewDidAppear()
            requestRefresh()
            displayScheduler?.flush()
        }

        override func viewWillDisappear() {
            super.viewWillDisappear()
            interactionController.dismiss()
            displayScheduler?.cancel()
        }

        private func requestRefresh() {
            guard isViewLoaded, !isTornDown else { return }
            displayScheduler?.request { [weak self] in self?.refreshSurface() }
        }

        private func refreshSurface() {
            guard isViewLoaded, !isTornDown else { return }
            // @Published emits before assignment. Read the current model here, on the
            // queued display turn; isAtLiveEdge is computed, not a publisher.
            chromeView.update(model: model, headerInset: headerInset, composerInset: composerInset)
            let hidesTable = !chromeView.showsTable
            if tableController.view.isHidden != hidesTable {
                tableController.view.isHidden = hidesTable
                tableController.reportReadVisibility()
                tableController.reportVoiceViewport()
            }
            interactionController.refresh()
        }

        private func applyAppearance() {
            view.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
            view.wantsLayer = true
            view.layer?.backgroundColor =
                NSColor(ChahuaTheme.conversationBackground(for: colorScheme)).cgColor
        }

        private func surfaceWindowDidChange() {
            guard isViewLoaded, !isTornDown else { return }
            tableController.reportReadVisibility()
            tableController.reportVoiceViewport()
            if view.window == nil {
                interactionController.dismiss()
                displayScheduler?.cancel()
            } else {
                requestRefresh()
            }
        }

        @objc private func readWindowChanged(_ notification: Notification) {
            guard isViewLoaded, let window = notification.object as? NSWindow,
                window === view.window
            else { return }
            tableController.reportReadVisibility()
            tableController.reportVoiceViewport()
        }

        @objc private func windowGeometryChanged(_ notification: Notification) {
            guard isViewLoaded, let window = notification.object as? NSWindow,
                window === view.window
            else { return }
            tableController.reportVoiceViewport()
            requestRefresh()
        }

        func tearDown() {
            guard !isTornDown else { return }
            isTornDown = true
            initialLoadTask?.cancel()
            initialLoadTask = nil
            subscriptions.removeAll()
            displayScheduler?.cancel()
            displayScheduler = nil
            chromeView.cancelPendingActions()
            interactionController.onRoutedActionsChanged = nil
            interactionController.dismiss()
            interactionController.timelineView = nil
            tableController.isSplitResizing = false
            tableController.tearDown()
            NotificationCenter.default.removeObserver(self)
        }

        deinit {
            initialLoadTask?.cancel()
            NotificationCenter.default.removeObserver(self)
        }
    }

    @MainActor
    private final class TimelineSurfaceView: NSView {
        var windowDidChange: (() -> Void)?
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowDidChange?()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            windowDidChange?()
        }

        override func setFrameOrigin(_ newOrigin: NSPoint) {
            let changed = frame.origin != newOrigin
            super.setFrameOrigin(newOrigin)
            if changed { windowDidChange?() }
        }
    }
#endif
