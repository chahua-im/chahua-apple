#if os(iOS)
    import ChahuaAPI
    import Combine
    import SwiftUI
    import UIKit

    @MainActor
    final class TimelineCollectionViewController: UIViewController, UICollectionViewDataSource,
        UICollectionViewDelegateFlowLayout, TimelineSelectionViewportSource
    {
        private struct Geometry: Equatable {
            let size: CGSize
            let insets: UIEdgeInsets

            var rowWidth: CGFloat {
                max(0, size.width - insets.left - insets.right)
            }
        }

        private struct Position {
            let messageID: TimelineRowID?
            var messageOffset: CGFloat
            let top: CGFloat
        }

        private struct ScrollAnimation {
            let targetY: CGFloat
            let requestID: Int?
        }

        private let model: ConversationTimelineModel
        private var rows: [TimelineRow] = []
        private let voiceReporter = VoiceTimelineReporter()
        private var voiceReferenceHeaderInset: CGFloat?
        private var isDisappearing = false
        var actions: TimelineBubbleActions {
            didSet {
                guard !actions.hasSameRendering(as: oldValue) else { return }
                rowActions = makeRowActions()
                guard isViewLoaded else { return }
                if actions.isSelectingMessages != oldValue.isSelectingMessages {
                    preparation = nil
                    requestDisplayUpdate()
                } else {
                    refreshVisibleRoots()
                }
            }
        }
        private lazy var rowActions = makeRowActions()
        var mediaContext: AppMediaContext? {
            didSet {
                guard mediaContext !== oldValue, isViewLoaded else { return }
                refreshVisibleRoots()
            }
        }

        var colorScheme: ColorScheme = .light {
            didSet {
                guard isViewLoaded else { return }
                applyConversationBackground()
            }
        }
        var messageTextSize = MessageTextSizePreference.defaultValue {
            didSet {
                guard messageTextSize != oldValue, isViewLoaded else { return }
                preparation = nil
                requestDisplayUpdate()
            }
        }
        var headerInset: CGFloat = 0 {
            didSet {
                guard headerInset != oldValue, isViewLoaded else { return }
                collectionView.contentInset.top = headerInset
                collectionView.verticalScrollIndicatorInsets.top = unobscuredHeaderInset
                view.setNeedsLayout()
            }
        }
        var visibleHeaderInset: CGFloat? {
            didSet {
                guard visibleHeaderInset != oldValue, isViewLoaded else { return }
                collectionView.verticalScrollIndicatorInsets.top = unobscuredHeaderInset
                requestDisplayUpdate()
            }
        }
        private var unobscuredHeaderInset: CGFloat {
            visibleHeaderInset ?? collectionView.adjustedContentInset.top
        }
        var composerInset: CGFloat = 0 {
            didSet {
                guard composerInset != oldValue, isViewLoaded else { return }
                // The composer inset is measured after the first layout and changes with
                // the keyboard. Keep the rows' distance from the bottom edge, so the live
                // edge or a revealed message stays just above the composer instead of
                // ending up behind it.
                let bounds = collectionView.bounds.height
                let contentHeight = collectionView.contentSize.height
                let distanceFromBottom =
                    contentHeight + oldValue - bounds - collectionView.contentOffset.y
                collectionView.contentInset.bottom = composerInset
                collectionView.verticalScrollIndicatorInsets.bottom = composerInset
                if !collectionView.isDragging, !collectionView.isDecelerating, bounds > 0 {
                    let minOffset = -collectionView.adjustedContentInset.top
                    let maxOffset = max(minOffset, contentHeight + composerInset - bounds)
                    let offset = min(max(maxOffset - distanceFromBottom, minOffset), maxOffset)
                    collectionView.contentOffset.y = offset
                }
                view.setNeedsLayout()
            }
        }
        var appLanguage = AppLanguage.selected.rawValue {
            didSet {
                guard appLanguage != oldValue, isViewLoaded else { return }
                beginningLabel.text = AppLanguage.localized("Beginning of conversation")
                preparation = nil
                requestDisplayUpdate()
            }
        }
        var showAllAvatars = ConversationTimelinePreferences.defaultShowAllAvatars {
            didSet {
                guard showAllAvatars != oldValue, isViewLoaded else { return }
                preparation = nil
                requestDisplayUpdate()
            }
        }
        var showDmDetails = ConversationTimelinePreferences.defaultShowDmDetails {
            didSet {
                guard showDmDetails != oldValue, isViewLoaded else { return }
                preparation = nil
                requestDisplayUpdate()
            }
        }
        var isWideChatLayout = false {
            didSet {
                guard isWideChatLayout != oldValue, isViewLoaded else { return }
                preparation = nil
                requestDisplayUpdate()
            }
        }
        private lazy var rowCache = TimelineRowCache(
            currentUserID: model.currentUserID, isThreadTimeline: model.threadID != nil)
        /// Prepared rows backing `rows`; on-demand measurement may refresh individual entries.
        private var preparedRows: [TimelineRowID: PreparedRow] = [:]
        private var preparation: TimelineLayoutPreparation?
        private var layoutEnvironment: TimelineLayoutEnvironment?
        private var displayScheduler: TimelineDisplayScheduler!
        private var unsettledRows: Set<TimelineRowID> = []
        private var unsettledRowCursor = 0
        private var heightChanges = IndexSet()
        private var completingSnapshot: TimelineHostSnapshot?
        private var cancellable: AnyCancellable?
        private var highlightedRowID: TimelineRowID?
        private var highlightTask: Task<Void, Never>?
        private var highlightNeedsRefresh = false
        private var latestSnapshot: TimelineHostSnapshot?
        private var installedRevision = -1
        private var installedWindowRevision = -1
        private var geometry: Geometry?
        private var position: Position?
        private var desiredRequest: TimelineScrollRequest?
        private var activeRequest: TimelineScrollRequest?
        private var lastStartedRequestID = 0
        private var scrollAnimation: ScrollAnimation?
        private var needsPlacement = false
        private var animateFollowing = false
        private var userScrolling = false
        private var selectionDragOffset: CGFloat?
        private var pendingSelectionDelta: CGFloat = 0
        private var applying = false
        private var draining = false
        private var isTornDown = false
        private var viewportHandoffGeneration = 0
        private var pendingViewportContext:
            (
                revision: Int, windowRevision: Int, requestID: Int?,
                reason: TimelineViewportChangeReason
            )?
        private var pendingCompletionID: Int?

        private let collectionView: TimelineCollectionView = {
            let layout = TimelineFlowLayout()
            layout.minimumLineSpacing = 0
            layout.sectionInset = .zero
            return TimelineCollectionView(frame: .zero, collectionViewLayout: layout)
        }()
        private let beginningLabel = UILabel()

        init(model: ConversationTimelineModel, actions: TimelineBubbleActions) {
            self.model = model
            self.actions = actions
            super.init(nibName: nil, bundle: nil)
            registerForTraitChanges([
                UITraitPreferredContentSizeCategory.self, UITraitDisplayScale.self,
                UITraitLayoutDirection.self,
            ]) { (controller: TimelineCollectionViewController, _: UITraitCollection) in
                controller.requestDisplayUpdate()
            }
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            model.selectionViewportSource = self
            applyConversationBackground()
            collectionView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(collectionView)
            // Negative content coordinates belong to the pull-down area, not the
            // fixed overlay or the first date separator's row.
            beginningLabel.font = .preferredFont(forTextStyle: .caption1)
            beginningLabel.adjustsFontForContentSizeCategory = true
            beginningLabel.textColor = .secondaryLabel
            beginningLabel.textAlignment = .center
            beginningLabel.text = AppLanguage.localized("Beginning of conversation")
            beginningLabel.isUserInteractionEnabled = false
            beginningLabel.isHidden = true
            collectionView.addSubview(beginningLabel)
            NSLayoutConstraint.activate([
                collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                collectionView.topAnchor.constraint(equalTo: view.topAnchor),
                collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            collectionView.dataSource = self
            collectionView.windowDidChange = { [weak self] in
                self?.reportReadVisibility()
                self?.reportVoiceViewport()
            }
            collectionView.delegate = self
            collectionView.keyboardDismissMode = .interactive
            // SwiftUI supplies the header/composer clearance explicitly, including the
            // system top inset when drawing under navigation chrome. Do not add it twice.
            collectionView.contentInsetAdjustmentBehavior = .never
            collectionView.contentInset.top = headerInset
            collectionView.verticalScrollIndicatorInsets.top = unobscuredHeaderInset
            collectionView.contentInset.bottom = composerInset
            collectionView.verticalScrollIndicatorInsets.bottom = composerInset
            collectionView.register(
                TimelineCollectionViewCell.self, forCellWithReuseIdentifier: "timeline")
            displayScheduler = TimelineDisplayScheduler(view: view)
            cancellable = model.updates.sink { [weak self] in self?.receive($0) }
            NotificationCenter.default.addObserver(
                self, selector: #selector(environmentChanged),
                name: NSLocale.currentLocaleDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(environmentChanged), name: .NSSystemTimeZoneDidChange,
                object: nil)
            for name in [
                UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification,
                UIWindow.didBecomeVisibleNotification, UIWindow.didBecomeHiddenNotification,
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(readWindowChanged(_:)), name: name, object: nil)
            }
        }

        private func applyConversationBackground() {
            let color = UIColor(ChahuaTheme.conversationBackground(for: colorScheme))
            view.backgroundColor = color
            collectionView.backgroundColor = color
        }

        private var currentGeometry: Geometry {
            .init(size: collectionView.bounds.size, insets: collectionView.adjustedContentInset)
        }

        private var availableRowWidth: CGFloat {
            currentGeometry.rowWidth
        }

        func configureVoiceViewport(_ target: VoiceTimelineTarget?, headerInset: CGFloat?) {
            let changed = voiceReporter.target != target
            guard changed || voiceReferenceHeaderInset != headerInset else { return }
            voiceReferenceHeaderInset = headerInset
            voiceReporter.target = target
            if changed, target != nil, isViewLoaded { refreshVisibleRoots() }
            reportVoiceViewport()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            isDisappearing = false
            reportReadVisibility()
            reportVoiceViewport()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            isDisappearing = true
            reportReadVisibility()
            voiceReporter.report(false)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            updateBeginningLabel()
            guard !applying else { return }
            requestDisplayUpdate()
            if installedRevision < 0 { displayScheduler.flush() }
        }

        private func updateGeometryIfNeeded() {
            guard availableRowWidth.isFinite, availableRowWidth > 0,
                collectionView.bounds.height > 0,
                geometry != currentGeometry || layoutEnvironment != currentEnvironment
            else { return }
            let previousPosition = position ?? capturePosition()
            let environmentChanged = layoutEnvironment != currentEnvironment
            applying = true
            stopPhysicalAnimation()
            UIView.performWithoutAnimation {
                collectionView.collectionViewLayout.invalidateLayout()
                if environmentChanged {
                    layoutEnvironment = currentEnvironment
                    unsettledRows = Set(rows.map(\.id))
                    unsettledRowCursor = 0
                    for index in visibleRowIndexes {
                        let oldHeight = preparedRows[rows[index].id]?.layout.size.height
                        let layout = exactLayout(for: rows[index])
                        if oldHeight != layout.size.height { heightChanges.insert(index) }
                    }
                    invalidateChangedHeights()
                    refreshVisibleRoots()
                }
                collectionView.layoutIfNeeded()
                restore(previousPosition)
                geometry = currentGeometry
                settleVisibleRows(preserving: previousPosition)
                position = capturePosition()
            }
            needsPlacement = true
            animateFollowing = false
            applying = false
            if !unsettledRows.isEmpty { requestDisplayUpdate() }
        }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int)
            -> Int
        {
            rows.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath)
            -> UICollectionViewCell
        {
            let cell =
                collectionView.dequeueReusableCell(withReuseIdentifier: "timeline", for: indexPath)
                as! TimelineCollectionViewCell
            let row = rows[indexPath.item]
            bind(cell, row: row)
            return cell
        }

        func collectionView(
            _ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
            forItemAt indexPath: IndexPath
        ) {
            guard let cell = cell as? TimelineCollectionViewCell else { return }
            bind(cell, row: rows[indexPath.item])
            cell.rowView.setVisible(true)
            guard !applying, !heightChanges.isEmpty else { return }
            let previousPosition = capturePosition()
            applying = true
            UIView.performWithoutAnimation {
                invalidateChangedHeights()
                collectionView.layoutIfNeeded()
                restore(previousPosition)
            }
            settleVisibleRows(preserving: previousPosition)
            position = capturePosition()
            applying = false
        }

        func collectionView(
            _ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
            forItemAt indexPath: IndexPath
        ) {
            (cell as? TimelineCollectionViewCell)?.rowView.clear()
        }

        func collectionView(
            _ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
            sizeForItemAt indexPath: IndexPath
        ) -> CGSize {
            // Flow layout can request metrics before the parent's viewDidLayoutSubviews runs.
            let width = availableRowWidth
            let row = rows[indexPath.item]
            let layout =
                unsettledRows.contains(row.id)
                ? preparedRows[row.id]?.layout ?? exactLayout(for: row) : exactLayout(for: row)
            return .init(width: width, height: layout.size.height)
        }

        private func rowContext(for row: TimelineRow) -> TimelineRowContext {
            .init(
                isHighlighted: row.id == highlightedRowID,
                currentUserID: model.currentUserID,
                isThreadTimeline: model.threadID != nil
            )
        }

        private var currentEnvironment: TimelineLayoutEnvironment {
            let traits = view.traitCollection
            let bodySize = MessageTextSizePreference.scaledBodySize(
                messageTextSize, compatibleWith: traits)
            return .current(
                timelineWidth: max(
                    1,
                    availableRowWidth
                        - (actions.isSelectingMessages ? TimelineRowView.selectionGutterWidth : 0)),
                displayScale: traits.displayScale,
                bodySize: bodySize,
                captionSize: MessageTextSizePreference.scaledSize(
                    messageTextSize,
                    systemSize: UIFont.preferredFont(
                        forTextStyle: .caption1, compatibleWith: traits
                    )
                    .pointSize, defaultSize: 12),
                caption2Size: MessageTextSizePreference.scaledSize(
                    messageTextSize,
                    systemSize: UIFont.preferredFont(
                        forTextStyle: .caption2, compatibleWith: traits
                    )
                    .pointSize, defaultSize: 11),
                avatarSize: UIFontMetrics(forTextStyle: .body).scaledValue(
                    for: 36, compatibleWith: traits),
                layoutDirection: view.effectiveUserInterfaceLayoutDirection == .rightToLeft
                    ? .rightToLeft : .leftToRight, language: appLanguage,
                showAllAvatars: showAllAvatars,
                showsMessageDetails: model.isGroupChat || showDmDetails,
                isWideChatLayout: isWideChatLayout)
        }

        private func exactLayout(for row: TimelineRow) -> TimelineRowLayout {
            let trace = ScrollPerformanceTrace.begin("Timeline.ExactLayout")
            defer { ScrollPerformanceTrace.end("Timeline.ExactLayout", trace) }
            let environment = layoutEnvironment ?? currentEnvironment
            guard environment.timelineWidth.isFinite, environment.timelineWidth > 0 else {
                return preparedRows[row.id]?.layout ?? .empty
            }
            let entry: PreparedRow
            if let installed = preparedRows[row.id], installed.environment == environment,
                installed.row == row
            {
                entry = installed
                ScrollPerformanceTrace.event("Timeline.PreparedHit")
            } else {
                ScrollPerformanceTrace.event("Timeline.Prepare")
                entry = rowCache.prepared(row, environment: environment)
                preparedRows[row.id] = entry
            }
            unsettledRows.remove(row.id)
            return entry.layout
        }

        private func bind(_ cell: TimelineCollectionViewCell, row: TimelineRow) {
            let trace = ScrollPerformanceTrace.begin("Timeline.Bind")
            defer { ScrollPerformanceTrace.end("Timeline.Bind", trace) }
            let oldHeight = preparedRows[row.id]?.layout.size.height
            let layout = exactLayout(for: row)
            if oldHeight != layout.size.height,
                let index = rows.firstIndex(where: { $0.id == row.id })
            {
                heightChanges.insert(index)
                requestDisplayUpdate()
            }
            guard let presentation = preparedRows[row.id]?.presentation else { return }
            cell.rowView.bind(
                .init(
                    presentation: presentation, layout: layout, context: rowContext(for: row),
                    actions: rowActions, mediaContext: mediaContext))
        }

        private func refreshVisibleRoots() {
            for path in collectionView.indexPathsForVisibleItems {
                guard rows.indices.contains(path.item),
                    let cell = collectionView.cellForItem(at: path) as? TimelineCollectionViewCell
                else { continue }
                bind(cell, row: rows[path.item])
            }
        }

        private var visibleRowIndexes: IndexSet {
            IndexSet(visibleItems().map(\.indexPath.item))
        }

        private func invalidateChangedHeights() {
            guard !heightChanges.isEmpty else { return }
            // FlowLayout's item invalidation can update a cell's height while retaining
            // following item positions. Rebuild the layout so the whole suffix reflows;
            // delegate sizes still come from our prepared row-layout cache.
            heightChanges.removeAll()
            collectionView.collectionViewLayout.invalidateLayout()
        }

        private func requestDisplayUpdate() {
            guard !isTornDown else { return }
            displayScheduler?.request { [weak self] in
                guard let self, !self.isTornDown, !self.applying else { return }
                self.updateGeometryIfNeeded()
                self.installIfPossible()
                self.settleNextHeightBatch()
            }
        }

        private func settleVisibleRows(preserving position: Position) {
            guard !unsettledRows.isEmpty || !heightChanges.isEmpty else { return }
            let trace = ScrollPerformanceTrace.begin("Timeline.SettleVisible")
            var passes = 0
            var changedHeights = 0
            defer {
                if trace != nil {
                    ScrollPerformanceTrace.event("Timeline.SettlePasses", count: passes)
                    ScrollPerformanceTrace.event(
                        "Timeline.SettleHeightChanges", count: changedHeights)
                }
                ScrollPerformanceTrace.end("Timeline.SettleVisible", trace)
            }
            while true {
                if trace != nil { passes += 1 }
                for item in visibleItems() {
                    let row = rows[item.indexPath.item]
                    let needsBinding = unsettledRows.contains(row.id)
                    let layout = exactLayout(for: row)
                    if needsBinding,
                        let cell = collectionView.cellForItem(at: item.indexPath)
                            as? TimelineCollectionViewCell
                    {
                        bind(cell, row: row)
                    }
                    if item.frame.height != layout.size.height {
                        heightChanges.insert(item.indexPath.item)
                    }
                }
                guard !heightChanges.isEmpty else { return }
                if trace != nil { changedHeights += heightChanges.count }
                UIView.performWithoutAnimation {
                    invalidateChangedHeights()
                    collectionView.layoutIfNeeded()
                    if model.state.live.followsLatest && model.isAtLiveEdge {
                        collectionView.setContentOffset(
                            .init(x: -collectionView.adjustedContentInset.left, y: bottomOffset),
                            animated: false)
                    } else {
                        restore(position)
                    }
                }
            }
        }

        @objc private func environmentChanged() {
            preparation = nil
            requestDisplayUpdate()
        }

        deinit {
            highlightTask?.cancel()
            NotificationCenter.default.removeObserver(self)
        }

        func tearDown() {
            isTornDown = true
            voiceReporter.target = nil
            if model.selectionViewportSource === self {
                model.suspendReadViewport()
                model.selectionViewportSource = nil
            }
            viewportHandoffGeneration += 1
            pendingViewportContext = nil
            pendingCompletionID = nil
            activeRequest = nil
            desiredRequest = nil
            cancellable?.cancel()
            cancellable = nil
            displayScheduler?.cancel()
            highlightTask?.cancel()
            NotificationCenter.default.removeObserver(self)
            if isViewLoaded {
                collectionView.delegate = nil
                for case let cell as TimelineCollectionViewCell in collectionView.visibleCells {
                    cell.rowView.clear()
                }
            }
        }

        private func settleNextHeightBatch() {
            guard !applying, !draining, scrollAnimation == nil, latestSnapshot == nil,
                layoutEnvironment == currentEnvironment,
                !unsettledRows.isEmpty || !heightChanges.isEmpty
            else { return }
            let trace = ScrollPerformanceTrace.begin("Timeline.HeightBatch")
            defer { ScrollPerformanceTrace.end("Timeline.HeightBatch", trace) }
            let previousPosition = position ?? capturePosition()
            let overscan = unobscuredViewport.insetBy(dx: 0, dy: -unobscuredViewport.height)
            let priority =
                (collectionView.collectionViewLayout.layoutAttributesForElements(in: overscan) ?? [])
                .filter {
                    $0.representedElementCategory == .cell
                        && rows.indices.contains($0.indexPath.item)
                }
                .map(\.indexPath.item)
            let deadline = ProcessInfo.processInfo.systemUptime + 0.004
            var count = 0
            applying = true
            var priorityIterator = priority.makeIterator()
            while count < 32 && ProcessInfo.processInfo.systemUptime < deadline {
                let index: Int
                if let next = priorityIterator.next() {
                    index = next
                } else {
                    guard unsettledRowCursor < rows.count else { break }
                    index = unsettledRowCursor
                    unsettledRowCursor += 1
                }
                guard unsettledRows.contains(rows[index].id) else { continue }
                let previousHeight = preparedRows[rows[index].id]?.layout.size.height
                let height = exactLayout(for: rows[index]).size.height
                if previousHeight != height { heightChanges.insert(index) }
                if let cell = collectionView.cellForItem(at: .init(item: index, section: 0))
                    as? TimelineCollectionViewCell
                {
                    bind(cell, row: rows[index])
                }
                count += 1
            }
            ScrollPerformanceTrace.event("Timeline.HeightsMeasured", count: count)
            UIView.performWithoutAnimation {
                invalidateChangedHeights()
                collectionView.layoutIfNeeded()
                if model.state.live.followsLatest && model.isAtLiveEdge {
                    collectionView.setContentOffset(
                        .init(x: -collectionView.adjustedContentInset.left, y: bottomOffset),
                        animated: false)
                } else {
                    restore(previousPosition)
                }
            }
            settleVisibleRows(preserving: previousPosition)
            position = capturePosition()
            applying = false
            if !unsettledRows.isEmpty || !heightChanges.isEmpty { requestDisplayUpdate() }
            reportViewport(reason: .layout)
        }

        private func makeRowActions() -> TimelineBubbleActions {
            .init(
                openMedia: actions.openMedia == nil
                    ? nil : { [weak self] in self?.actions.openMedia?($0) },
                toggleDisplayOption: { [weak self] in self?.model.toggleDisplayOption(for: $0, $1)
                },
                openSticker: actions.openSticker == nil
                    ? nil : { [weak self] in self?.actions.openSticker?($0) },
                openReply: actions.openReply == nil
                    ? nil : { [weak self] in self?.actions.openReply?($0) },
                openSystemMessage: actions.openSystemMessage == nil
                    ? nil : { [weak self] in self?.actions.openSystemMessage?($0) },
                toggleBlockedGroup: actions.toggleBlockedGroup == nil
                    ? nil : { [weak self] in self?.actions.toggleBlockedGroup?($0) },
                openReactionDetails: actions.openReactionDetails == nil
                    ? nil : { [weak self] in self?.actions.openReactionDetails?($0) },
                replyToMessage: actions.replyToMessage == nil
                    ? nil : { [weak self] in self?.actions.replyToMessage?($0) },
                editMessage: actions.editMessage == nil
                    ? nil : { [weak self] in self?.actions.editMessage?($0) },
                deleteMessage: actions.deleteMessage == nil
                    ? nil : { [weak self] in self?.actions.deleteMessage?($0) },
                openThread: actions.openThread == nil
                    ? nil : { [weak self] in self?.actions.openThread?($0) },
                openLink: actions.openLink == nil
                    ? nil : { [weak self] in self?.actions.openLink?($0) },
                openMention: actions.openMention == nil
                    ? nil : { [weak self] in self?.actions.openMention?($0) },
                openFailedMessage: actions.openFailedMessage == nil
                    ? nil : { [weak self] in self?.actions.openFailedMessage?($0) },
                openContextMenu: actions.openContextMenu == nil || actions.isSelectingMessages
                    || actions.interactionContext.isReadOnly
                    ? nil : { [weak self] in self?.actions.openContextMenu?($0, $1) },
                toggleReaction: actions.toggleReaction == nil
                    ? nil : { [weak self] in self?.actions.toggleReaction?($0, $1) },
                pendingReactionMessageIDs: actions.pendingReactionMessageIDs,
                interactionContext: actions.interactionContext,
                editablePendingMessageIDs: actions.editablePendingMessageIDs,
                removablePendingMessageIDs: actions.removablePendingMessageIDs,
                editPendingMessage: actions.editPendingMessage == nil
                    ? nil : { [weak self] in self?.actions.editPendingMessage?($0) },
                removePendingMessage: actions.removePendingMessage == nil
                    ? nil : { [weak self] in self?.actions.removePendingMessage?($0) },
                isSelectingMessages: actions.isSelectingMessages,
                selectedMessageIDs: actions.selectedMessageIDs,
                toggleMessageSelection: actions.toggleMessageSelection == nil
                    ? nil : { [weak self] in self?.actions.toggleMessageSelection?($0) },
                endMessageSelection: actions.endMessageSelection == nil
                    ? nil : { [weak self] in self?.actions.endMessageSelection?() },
                forwardMessage: actions.forwardMessage == nil
                    ? nil : { [weak self] in self?.actions.forwardMessage?($0) },
                openForwardedMessages: actions.openForwardedMessages == nil
                    ? nil : { [weak self] in self?.actions.openForwardedMessages?($0) },
                isSelectionBusy: actions.isSelectionBusy,
                selectionMessages: actions.selectionMessages,
                removeSelectedMessage: actions.removeSelectedMessage == nil
                    ? nil : { [weak self] in self?.actions.removeSelectedMessage?($0) },
                openAttachment: actions.openAttachment == nil
                    ? nil : { [weak self] in self?.actions.openAttachment?($0, $1) }
            )
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            viewportHandoffGeneration += 1
            pendingCompletionID = nil
            userScrolling = true
            activeRequest = nil
            desiredRequest = nil
            stopPhysicalAnimation()
            selectionDragOffset = actions.isSelectingMessages ? scrollView.contentOffset.y : nil
            pendingSelectionDelta = 0
            model.userScrollBegan()
        }

        private func updateBeginningLabel() {
            beginningLabel.isHidden =
                !model.state.olderBoundaryIsKnownStart || model.state.older != .idle
                || collectionView.numberOfItems(inSection: 0) == 0
                || collectionView.contentOffset.y >= -collectionView.adjustedContentInset.top
            let height = max(48, beginningLabel.font.lineHeight + 16)
            beginningLabel.frame = CGRect(
                x: 0, y: -height, width: collectionView.bounds.width, height: height)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            updateBeginningLabel()
            if userScrolling, actions.isSelectingMessages {
                let offset = scrollView.contentOffset.y
                if !applying, let previous = selectionDragOffset {
                    let delta = clampedOffset(offset) - clampedOffset(previous)
                    if delta != 0 { pendingSelectionDelta = delta }
                }
                selectionDragOffset = offset
            }
            guard !applying, geometry == currentGeometry else { return }
            let trace = ScrollPerformanceTrace.begin("Timeline.Scroll")
            defer { ScrollPerformanceTrace.end("Timeline.Scroll", trace) }
            let viewport = unobscuredViewport
            // Only boundary/tall rows can move individual media into or out of view.
            // Row visibility itself is owned by willDisplay/didEndDisplaying.
            for case let cell as TimelineCollectionViewCell in collectionView.visibleCells {
                cell.rowView.refreshMediaVisibility(isFullyVisible: viewport.contains(cell.frame))
            }
            let items = visibleItems()
            position = capturePosition(visibleItems: items)
            // Geometry is settled even while the reader is moving. Prefetch during the
            if !unsettledRows.isEmpty { requestDisplayUpdate() }
            // gesture/deceleration, not only after scrolling has come to a complete stop.
            reportViewport(reason: userScrolling ? .user : .layout, visibleItems: items)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            guard !decelerate else { return }
            userScrolling = false
            installIfPossible(reason: .user)
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            userScrolling = false
            installIfPossible(reason: .user)
        }

        func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
            view.setNeedsLayout()
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            // UIKit's callback has no request identity. An interrupted animation must not
            // complete a newer navigation: only the currently owned, reached target can finish.
            guard !applying, !userScrolling, !scrollView.isDragging, !scrollView.isDecelerating,
                let animation = scrollAnimation, geometry == currentGeometry,
                abs(scrollView.contentOffset.y - animation.targetY) <= 0.5,
                activeRequest?.id == animation.requestID
            else { return }
            scrollAnimation = nil
            applying = true
            settleVisibleRows(preserving: capturePosition())
            applying = false
            if let id = animation.requestID {
                finishRequest(id: id)
            }
            requestDisplayUpdate()
        }

        private func receive(_ snapshot: TimelineHostSnapshot) {
            guard !isTornDown else { return }
            updateBeginningLabel()
            // A subscriber can synchronously publish another snapshot before this subscriber
            // receives the outer send. The subject's current value also resolves same-revision
            // acknowledgement/cancellation ordering without resurrecting the outer intent.
            let current = model.updates.value
            let newest = current.revision >= snapshot.revision ? current : snapshot
            guard newest.revision >= installedRevision,
                newest.revision >= (latestSnapshot?.revision ?? -1)
            else { return }
            if let old = preparation,
                old.snapshot.revision != newest.revision
                    || old.snapshot.windowRevision != newest.windowRevision
            {
                let retained = Set(rows.map(\.id)).union(newest.rows.map(\.id))
                rowCache.remove(Set(old.snapshot.rows.map(\.id)).subtracting(retained))
                preparation = nil
            }
            latestSnapshot = newest
            requestDisplayUpdate()
            if installedRevision < 0 || newest.pendingScroll != nil { displayScheduler?.flush() }
        }

        private func installIfPossible(reason: TimelineViewportChangeReason = .programmatic) {
            guard !isTornDown, !applying, !draining, displayScheduler != nil,
                availableRowWidth.isFinite, availableRowWidth > 0, collectionView.bounds.height > 0
            else { return }
            draining = true
            repeat {
                if let snapshot = latestSnapshot {
                    let needsRows =
                        installedRevision != snapshot.revision
                        || installedWindowRevision != snapshot.windowRevision
                    if needsRows {
                        let environment = currentEnvironment
                        if preparation?.snapshot.revision != snapshot.revision
                            || preparation?.snapshot.windowRevision != snapshot.windowRevision
                            || preparation?.environment != environment
                        {
                            preparation = TimelineLayoutPreparation(
                                snapshot: snapshot, environment: environment, cache: rowCache)
                        }
                        guard let work = preparation else { break }
                        guard work.advance(cache: rowCache) else {
                            requestDisplayUpdate()
                            break
                        }
                        guard model.updates.value.revision == work.snapshot.revision,
                            model.updates.value.windowRevision == work.snapshot.windowRevision,
                            currentEnvironment == work.environment
                        else {
                            preparation = nil
                            latestSnapshot = model.updates.value
                            requestDisplayUpdate()
                            break
                        }
                    }
                    latestSnapshot = nil
                    desiredRequest = model.updates.value.pendingScroll
                    if needsRows, let work = preparation {
                        installRows(snapshot, prepared: work)
                        preparation = nil
                    }
                    if applying { break }
                    if needsRows {
                        if latestSnapshot == nil {
                            applyScrollIntent()
                        } else {
                            requestDisplayUpdate()
                        }
                        break
                    }
                    continue
                }
                applyScrollIntent()
                if latestSnapshot == nil { break }
                if latestSnapshot != nil {
                    requestDisplayUpdate()
                    break
                }
            } while !applying
            draining = false
            guard !applying else { return }
            refreshHighlightIfNeeded()
            reportViewport(reason: reason)
        }

        private func installRows(
            _ snapshot: TimelineHostSnapshot, prepared: TimelineLayoutPreparation
        ) {
            // Synchronous installation work only; UIKit's batch completion can arrive later.
            let trace = ScrollPerformanceTrace.begin("Timeline.Install")
            defer { ScrollPerformanceTrace.end("Timeline.Install", trace) }
            applying = true
            stopPhysicalAnimation()
            collectionView.layoutIfNeeded()
            var previousPosition =
                geometry == currentGeometry ? capturePosition() : (position ?? capturePosition())
            heightChanges.removeAll()
            for (index, row) in snapshot.rows.enumerated() {
                // Insertions are sized by the batch update; only surviving rows can resize.
                guard let old = preparedRows[row.id], let new = prepared.rows[row.id], old !== new,
                    old.layout.size.height != new.layout.size.height
                else { continue }
                // A collapse near the end of a tall row must not leave the reader
                // looking at the next message. Expansion keeps the exact old inset.
                if previousPosition.messageID == row.id,
                    old.row.displayOptions != row.displayOptions,
                    old.layout.size.height > new.layout.size.height
                {
                    previousPosition.messageOffset = max(
                        previousPosition.messageOffset,
                        unobscuredHeaderInset - collectionView.adjustedContentInset.top)
                }
                heightChanges.insert(index)
            }
            preparedRows = prepared.rows
            layoutEnvironment = prepared.environment
            unsettledRows.removeAll()
            let reset = installedWindowRevision != snapshot.windowRevision || installedRevision < 0
            let change =
                reset ? TimelineChange.reset : TimelineChange.compute(from: rows, to: snapshot.rows)
            let removed = Set(rows.map(\.id)).subtracting(Set(snapshot.rows.map(\.id)))
            rowCache.remove(removed)

            UIView.performWithoutAnimation {
                switch change {
                case .reset:
                    ScrollPerformanceTrace.event(
                        "Timeline.InstallReset", count: snapshot.rows.count)
                    rows = snapshot.rows
                    collectionView.reloadData()
                    finishInstalling(snapshot, reloads: [], position: previousPosition)
                    completeInstallation()
                case .incremental(let removals, let insertions, let reloads):
                    ScrollPerformanceTrace.event("Timeline.InstallIncremental")
                    ScrollPerformanceTrace.event("Timeline.RowsRemoved", count: removals.count)
                    ScrollPerformanceTrace.event("Timeline.RowsInserted", count: insertions.count)
                    ScrollPerformanceTrace.event("Timeline.RowsReloaded", count: reloads.count)
                    if removals.isEmpty && insertions.isEmpty {
                        rows = snapshot.rows
                        finishInstalling(snapshot, reloads: reloads, position: previousPosition)
                        completeInstallation()
                    } else {
                        // UIKit may deliver even a nonanimated batch completion later. Settle
                        // the reader's geometry before returning, but serialize new batches
                        // until both layout and the native completion have finished.
                        var batchCompleted = false
                        var layoutCompleted = false
                        collectionView.performBatchUpdates {
                            self.rows = snapshot.rows
                            self.collectionView.deleteItems(
                                at: removals.map { .init(item: $0, section: 0) })
                            self.collectionView.insertItems(
                                at: insertions.map { .init(item: $0, section: 0) })
                        } completion: { [weak self] _ in
                            batchCompleted = true
                            if layoutCompleted { self?.completeInstallation() }
                        }
                        finishInstalling(snapshot, reloads: reloads, position: previousPosition)
                        layoutCompleted = true
                        if batchCompleted { completeInstallation() }
                    }
                }
            }
        }

        private func finishInstalling(
            _ snapshot: TimelineHostSnapshot, reloads: IndexSet, position previousPosition: Position
        ) {
            // Anchor compensation belongs to the same display transaction as the row
            // mutation, not the potentially delayed batch-completion callback.
            UIView.performWithoutAnimation {
                refreshVisibleRoots()
                invalidateChangedHeights()
                collectionView.layoutIfNeeded()
                restore(previousPosition)
                geometry = currentGeometry
                position = capturePosition()
            }
            completingSnapshot = snapshot
            needsPlacement = true
            animateFollowing = snapshot.animateFollowing
        }

        private func completeInstallation() {
            applying = false
            if let snapshot = completingSnapshot {
                installedRevision = snapshot.revision
                installedWindowRevision = snapshot.windowRevision
                completingSnapshot = nil
            }
            // Defer the drain until the initiating performWithoutAnimation scope has returned,
            // including when UIKit invokes its completion synchronously. Only scrolling animates.
            if !draining {
                requestDisplayUpdate()
            }
        }

        private func applyScrollIntent() {
            let retarget = needsPlacement
            needsPlacement = false
            let shouldAnimateFollowing = animateFollowing
            animateFollowing = false
            applying = true
            defer { applying = false }

            if let request = desiredRequest {
                if activeRequest?.id != request.id {
                    activeRequest = nil
                    stopPhysicalAnimation()
                    guard request.id > lastStartedRequestID else { return }
                    lastStartedRequestID = request.id
                    activeRequest = request
                    userScrolling = false
                    switch request.intent {
                    case .reveal(let id, _, true), .reaction(let id, _, true):
                        if rows.contains(where: { $0.id == id }) { highlightRow(id) }
                    default:
                        break
                    }
                }
                guard retarget || scrollAnimation == nil else { return }
                execute(request)
            } else {
                if activeRequest != nil {
                    activeRequest = nil
                    stopPhysicalAnimation()
                }
                if retarget, model.state.live.followsLatest, model.isAtLiveEdge {
                    scroll(to: bottomOffset, animated: shouldAnimateFollowing, requestID: nil)
                }
            }
        }

        private var unobscuredViewport: CGRect {
            documentViewport(topInset: unobscuredHeaderInset)
        }

        private func documentViewport(topInset: CGFloat) -> CGRect {
            let insets = collectionView.adjustedContentInset
            return CGRect(
                x: collectionView.contentOffset.x + insets.left,
                y: collectionView.contentOffset.y + topInset,
                width: availableRowWidth,
                height: max(0, collectionView.bounds.height - topInset - insets.bottom)
            )
        }

        private func visibleItems(in viewport: CGRect? = nil) -> [UICollectionViewLayoutAttributes]
        {
            let trace = ScrollPerformanceTrace.begin("Timeline.VisibleGeometry")
            defer { ScrollPerformanceTrace.end("Timeline.VisibleGeometry", trace) }
            let visible = viewport ?? unobscuredViewport
            // Visible cells can lag an offset change until the next display pass. Layout
            // geometry identifies the reader's message even if its cell is not installed yet.
            return
                (collectionView.collectionViewLayout.layoutAttributesForElements(in: visible) ?? [])
                .filter {
                    $0.representedElementCategory == .cell
                        && rows.indices.contains($0.indexPath.item)
                        && $0.frame.intersects(visible)
                }
        }

        private func capturePosition(
            visibleItems items: [UICollectionViewLayoutAttributes]? = nil
        ) -> Position {
            let viewport = documentViewport(topInset: collectionView.adjustedContentInset.top)
            let top = viewport.minY
            let message = (items ?? visibleItems(in: viewport)).lazy.filter {
                guard $0.frame.intersects(viewport) else { return false }
                if case .message = self.rows[$0.indexPath.item] { return true }
                return false
            }.min(by: { $0.indexPath < $1.indexPath })
            if let message {
                return .init(
                    messageID: rows[message.indexPath.item].id,
                    messageOffset: message.frame.minY - top, top: top)
            }
            return .init(messageID: nil, messageOffset: 0, top: top)
        }

        private func restore(_ position: Position) {
            var top = position.top
            if let id = position.messageID, let index = rows.firstIndex(where: { $0.id == id }),
                let frame = collectionView.layoutAttributesForItem(
                    at: .init(item: index, section: 0))?.frame
            {
                top = frame.minY - position.messageOffset
            }
            // If the message was removed, retain the old document position within the new limits.
            let y = clampedOffset(top - collectionView.adjustedContentInset.top)
            collectionView.setContentOffset(
                .init(x: -collectionView.adjustedContentInset.left, y: y), animated: false)
        }

        private var bottomOffset: CGFloat {
            max(
                -collectionView.adjustedContentInset.top,
                collectionView.contentSize.height - collectionView.bounds.height
                    + collectionView.adjustedContentInset.bottom)
        }

        private func clampedOffset(_ y: CGFloat) -> CGFloat {
            min(bottomOffset, max(-collectionView.adjustedContentInset.top, y))
        }

        private func execute(_ request: TimelineScrollRequest) {
            switch request.intent {
            case .bottom(let animated):
                if let index = rows.indices.last { prepareScrollTarget(index) }
                scroll(to: bottomOffset, animated: animated, requestID: request.id)
            case .reveal(let id, let animated, _), .reaction(let id, let animated, _),
                .readBoundary(let id, let animated):
                guard let index = rows.firstIndex(where: { $0.id == id }) else {
                    finishRequest(id: request.id)
                    return
                }
                prepareScrollTarget(index)
                guard
                    let frame = collectionView.layoutAttributesForItem(
                        at: .init(item: index, section: 0))?.frame
                else {
                    finishRequest(id: request.id)
                    return
                }
                let insets = collectionView.adjustedContentInset
                let topInset = unobscuredHeaderInset
                let height = unobscuredViewport.height
                let target: CGFloat
                if case .readBoundary = request.intent {
                    target = frame.maxY - collectionView.bounds.height + insets.bottom
                } else if case .reaction = request.intent {
                    let region = preparedRows[id]?.layout.reactionRegion(in: frame) ?? frame
                    target = region.midY - height / 2 - topInset
                } else {
                    target =
                        id == .unreadSeparator
                        ? frame.minY - topInset
                        : frame.minY - max(0, (height - frame.height) / 2) - topInset
                }
                scroll(to: target, animated: animated, requestID: request.id)
            }
        }

        private func prepareScrollTarget(_ index: Int) {
            let layout = exactLayout(for: rows[index])
            let path = IndexPath(item: index, section: 0)
            guard
                collectionView.layoutAttributesForItem(at: path)?.frame.height != layout.size.height
            else { return }
            heightChanges.insert(index)
            UIView.performWithoutAnimation {
                invalidateChangedHeights()
                collectionView.layoutIfNeeded()
            }
        }
        private func scroll(to y: CGFloat, animated: Bool, requestID: Int?) {
            stopPhysicalAnimation()
            let target = clampedOffset(y)
            let shouldAnimate = animated && abs(collectionView.contentOffset.y - target) > 0.5
            if shouldAnimate {
                scrollAnimation = .init(targetY: target, requestID: requestID)
            }
            collectionView.setContentOffset(
                .init(x: -collectionView.adjustedContentInset.left, y: target),
                animated: shouldAnimate)
            if !shouldAnimate || abs(collectionView.contentOffset.y - target) <= 0.5 {
                scrollAnimation = nil
                settleVisibleRows(preserving: capturePosition())
                if let requestID {
                    finishRequest(id: requestID)
                }
            }
        }

        private func stopPhysicalAnimation() {
            guard scrollAnimation != nil else { return }
            scrollAnimation = nil
            // A nonanimated offset assignment stops UIScrollView's physical animation. Clear
            // ownership first so any callback caused by interruption cannot acknowledge it.
            collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        }

        private func finishRequest(id: Int) {
            guard !isTornDown, pendingCompletionID != id, activeRequest?.id == id,
                installedRevision == model.updates.value.revision,
                model.updates.value.pendingScroll?.id == id
            else { return }
            position = capturePosition()
            pendingCompletionID = id
            let revision = installedRevision
            let windowRevision = installedWindowRevision
            let reachedGeometry = currentGeometry
            let environment = currentEnvironment
            // Initial placement can finish inside viewDidLayoutSubviews or a
            // synchronous model subscriber. Acknowledge only after that update.
            DispatchQueue.main.async { [weak self] in
                guard let self, !isTornDown, pendingCompletionID == id else { return }
                pendingCompletionID = nil
                guard activeRequest?.id == id, model.updates.value.pendingScroll?.id == id,
                    !userScrolling, !collectionView.isDragging, !collectionView.isDecelerating
                else { return }
                guard revision == installedRevision, revision == model.updates.value.revision,
                    windowRevision == installedWindowRevision,
                    windowRevision == model.updates.value.windowRevision,
                    reachedGeometry == currentGeometry, environment == currentEnvironment,
                    !applying, !draining
                else {
                    needsPlacement = true
                    requestDisplayUpdate()
                    return
                }
                position = capturePosition()
                activeRequest = nil
                model.scrollRequestDidFinish(id: id)
                // The acknowledgment schedules its pending=nil snapshot. We are
                // already outside SwiftUI/native layout: drain that snapshot now
                // so the arrived viewport is handed back on the next main turn,
                // not after another display tick. A following send can then reuse
                // the live window rather than starting a history navigation.
                displayScheduler?.flush()
            }
        }

        private func highlightRow(_ id: TimelineRowID) {
            highlightedRowID = id
            highlightNeedsRefresh = true
            highlightTask?.cancel()
            highlightTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(1.5))
                } catch {
                    return
                }
                guard let self, self.highlightedRowID == id else { return }
                self.highlightedRowID = nil
                self.highlightNeedsRefresh = true
                self.refreshHighlightIfNeeded()
            }
        }

        private func refreshHighlightIfNeeded() {
            guard highlightNeedsRefresh, !applying else { return }
            highlightNeedsRefresh = false
            applying = true
            UIView.performWithoutAnimation {
                refreshVisibleRoots()
                collectionView.layoutIfNeeded()
            }
            applying = false
        }

        private var hasCurrentViewport: Bool {
            !isTornDown && !applying && !draining && latestSnapshot == nil && scrollAnimation == nil
                && installedRevision >= 0 && installedRevision == model.updates.value.revision
                && geometry == currentGeometry && layoutEnvironment == currentEnvironment
        }

        func visibleMessageIDsForSelection() -> [MessageID]? {
            guard hasCurrentViewport, view.window != nil, !unobscuredViewport.isEmpty else {
                return nil
            }
            return visibleItems().sorted { $0.indexPath < $1.indexPath }
                .compactMap { rows[$0.indexPath.item].messageID }
        }

        private func reportVoiceViewport() {
            guard voiceReporter.target != nil else { return }
            guard isViewLoaded, !isDisappearing, !isTornDown,
                collectionView.window?.isHidden == false
            else {
                voiceReporter.report(false)
                return
            }
            guard !applying else { return }
            guard
                let index = voiceReporter.rowIndex(
                    in: rows, chatID: model.chatID, revision: installedRevision),
                let row = collectionView.layoutAttributesForItem(
                    at: .init(item: index, section: 0)),
                let layout = preparedRows[rows[index].id]?.layout,
                let region = voiceReporter.region(for: rows[index], layout: layout, in: row.frame)
            else {
                voiceReporter.report(false)
                return
            }
            var viewport = unobscuredViewport
            if let inset = voiceReferenceHeaderInset {
                viewport = VoiceTimelineVisibility.referenceViewport(
                    viewport, scrollTop: collectionView.contentOffset.y,
                    bottomLimit: collectionView.contentSize.height - collectionView.bounds.height
                        + collectionView.adjustedContentInset.bottom, headerInset: inset)
            }
            voiceReporter.report(region: region, in: viewport)
        }

        private var allowsReadTracking: Bool {
            guard !isDisappearing, let window = view.window, window.isKeyWindow else {
                return false
            }
            var ancestor: UIView? = collectionView
            while let current = ancestor {
                if current.isHidden { return false }
                ancestor = current.superview
            }
            return true
        }

        @objc private func readWindowChanged(_ notification: Notification) {
            guard let window = notification.object as? UIWindow, window === view.window else {
                return
            }
            reportReadVisibility()
        }

        private func reportReadVisibility() {
            let visible = allowsReadTracking
            model.updateWindowVisibility(visible: visible, focused: visible)
            if visible {
                reportViewport(reason: .layout)
            } else {
                model.suspendReadViewport()
            }
        }

        private func reportViewport(
            reason: TimelineViewportChangeReason,
            visibleItems items: [UICollectionViewLayoutAttributes]? = nil
        ) {
            reportVoiceViewport()
            guard hasCurrentViewport,
                reason == .user
                    || (!userScrolling && !collectionView.isDragging
                        && !collectionView.isDecelerating)
            else { return }
            let visibleItems = items ?? visibleItems()
            position = capturePosition(visibleItems: visibleItems)
            let visible = visibleItems.map(\.indexPath.item)
            let orderedItems = visibleItems.sorted { $0.indexPath < $1.indexPath }
            let unobscured = unobscuredViewport
            var visibleMessageIDs: [MessageID] = []
            var visibleMessageEndIDs: [MessageID] = []
            var visibleReactionMessageIDs: [MessageID] = []
            for item in orderedItems {
                let row = rows[item.indexPath.item]
                guard let id = row.messageID else { continue }
                visibleMessageIDs.append(id)
                guard let layout = preparedRows[row.id]?.layout else { continue }
                if layout.isMessageEndVisible(in: item.frame, viewport: unobscured) {
                    visibleMessageEndIDs.append(id)
                }
                if let region = layout.reactionRegion(in: item.frame) {
                    let intersection = region.intersection(unobscured)
                    if intersection.width > 0 && intersection.height > 0 {
                        visibleReactionMessageIDs.append(id)
                    }
                }
            }
            let height = max(
                0,
                collectionView.bounds.height - collectionView.adjustedContentInset.top
                    - collectionView.adjustedContentInset.bottom)
            let maxTop = max(0, collectionView.contentSize.height - height)
            let top = min(
                maxTop,
                max(0, collectionView.contentOffset.y + collectionView.adjustedContentInset.top))
            let viewport = TimelineViewport(
                firstVisibleIndex: visible.min(),
                lastVisibleIndex: visible.max(),
                distanceToTop: top,
                distanceToBottom: maxTop - top,
                height: unobscured.height,
                visibleMessageIDs: visibleMessageIDs,
                visibleMessageEndIDs: visibleMessageEndIDs,
                allowsReadTracking: allowsReadTracking,
                visibleReactionMessageIDs: visibleReactionMessageIDs,
                scrollOffsetY: collectionView.contentOffset.y)
            viewportHandoffGeneration += 1
            let generation = viewportHandoffGeneration
            let revision = installedRevision
            let windowRevision = installedWindowRevision
            let reportedGeometry = currentGeometry
            let environment = currentEnvironment
            let requestID = model.updates.value.pendingScroll?.id
            let retainedUserReason =
                pendingViewportContext?.revision == revision
                && pendingViewportContext?.windowRevision == windowRevision
                && pendingViewportContext?.requestID == requestID
                && pendingViewportContext?.reason == .user
            let reportReason: TimelineViewportChangeReason =
                reason == .user || retainedUserReason ? .user : reason
            pendingViewportContext = (revision, windowRevision, requestID, reportReason)
            // UIScrollView delegates also run synchronously for SwiftUI inset and
            // layout changes. Coalesce those reports and reject obsolete geometry,
            // snapshots, navigation, and hosts before publishing read/live state.
            DispatchQueue.main.async { [weak self] in
                guard let self, !isTornDown, viewportHandoffGeneration == generation else { return }
                pendingViewportContext = nil
                guard revision == installedRevision, revision == model.updates.value.revision,
                    windowRevision == installedWindowRevision,
                    windowRevision == model.updates.value.windowRevision,
                    reportedGeometry == currentGeometry, environment == currentEnvironment,
                    model.updates.value.pendingScroll?.id == requestID,
                    !applying, !draining, latestSnapshot == nil, scrollAnimation == nil,
                    view.window != nil,
                    reportReason == .user
                        || (!userScrolling && !collectionView.isDragging
                            && !collectionView.isDecelerating)
                else { return }
                var report = viewport
                report.allowsReadTracking = report.allowsReadTracking && allowsReadTracking
                if reportReason == .user, actions.isSelectingMessages {
                    report.userScrollDelta = pendingSelectionDelta
                    pendingSelectionDelta = 0
                }
                model.viewportDidChange(report, reason: reportReason, revision: revision)
            }
        }
    }

    // UIKit does not notify a representable controller when its view is moved to
    // another window without a navigation transition.
    private final class TimelineCollectionView: UICollectionView {
        var windowDidChange: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            windowDidChange?()
        }
    }

    private final class TimelineFlowLayout: UICollectionViewFlowLayout {
        override func prepare() {
            super.prepare()
            guard let collectionView else { return }
            let insets = collectionView.adjustedContentInset
            let available = max(0, collectionView.bounds.height - insets.top - insets.bottom)
            let contentHeight = super.collectionViewContentSize.height - sectionInset.top
            let scale = max(1, collectionView.traitCollection.displayScale)
            let padding =
                collectionView.numberOfSections > 0
                    && collectionView.numberOfItems(inSection: 0) > 0
                ? (max(0, available - contentHeight) * scale).rounded(.down) / scale : 0
            guard sectionInset.top != padding else { return }
            // SwiftUI cannot position the native flow layout's short document.
            // Section geometry gives real rows bottom alignment without fake items.
            sectionInset.top = padding
            super.prepare()
        }

        override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
            newBounds.size != collectionView?.bounds.size
        }

        override func invalidationContext(forBoundsChange newBounds: CGRect)
            -> UICollectionViewLayoutInvalidationContext
        {
            let context = super.invalidationContext(forBoundsChange: newBounds)
            if newBounds.width != collectionView?.bounds.width,
                let context = context as? UICollectionViewFlowLayoutInvalidationContext
            {
                context.invalidateFlowLayoutDelegateMetrics = true
            }
            return context
        }
    }

#endif
