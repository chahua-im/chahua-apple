#if os(iOS)
    import ChahuaAPI
    import Combine
    import Kingfisher
    import SwiftUI
    import UIKit

    struct ImageDetailPlatformView: UIViewControllerRepresentable {
        let gallery: MessageImageGallery
        let mediaContext: AppMediaContext?
        let onDismiss: () -> Void
        var playbackClearance: CGFloat = 0
        var onHeaderLayout: ((CGFloat) -> Void)? = nil

        func makeUIViewController(context: Context) -> ImageDetailViewControllerIOS {
            ImageDetailViewControllerIOS(
                gallery: gallery, mediaContext: mediaContext, onDismiss: onDismiss)
        }

        func updateUIViewController(_ controller: ImageDetailViewControllerIOS, context: Context) {
            controller.onDismiss = onDismiss
            controller.onHeaderLayout = onHeaderLayout
            controller.playbackClearance = playbackClearance
            controller.updateGallery(gallery)
        }

        static func dismantleUIViewController(
            _ controller: ImageDetailViewControllerIOS, coordinator: ()
        ) {
            controller.tearDown()
        }
    }

    @MainActor
    final class ImageDetailViewControllerIOS: UIViewController, UIScrollViewDelegate,
        UIGestureRecognizerDelegate, UIAdaptivePresentationControllerDelegate
    {
        private(set) var gallery: MessageImageGallery
        private let mediaContext: AppMediaContext?
        var onDismiss: () -> Void
        var onHeaderLayout: ((CGFloat) -> Void)?
        var playbackClearance: CGFloat = 0 {
            didSet { if playbackClearance != oldValue { viewIfLoaded?.setNeedsLayout() } }
        }
        private var reportedHeaderBottom: CGFloat = 0

        private let backdrop = UIView()
        private let pager = ImageDetailPagerIOS()
        private let chrome = ImageDetailChromeIOS()
        private let backButton = UIButton(type: .system)
        private let titlePill = UIVisualEffectView(effect: nil)
        private let titleLabel = UILabel()
        private let sentAtLabel = UILabel()
        private let moreButton = ImageDetailMenuButtonIOS(type: .system)
        private let countLabel = UILabel()
        private let feedbackPill = UIVisualEffectView(
            effect: UIBlurEffect(style: .systemMaterialDark))
        private let feedbackLabel = UILabel()
        private let previousButton = UIButton(type: .system)
        private let nextButton = UIButton(type: .system)
        private lazy var dismissPan = UIPanGestureRecognizer(
            target: self, action: #selector(dragToDismiss(_:)))
        private var pages: [Int: any ImageDetailPageContentIOS] = [:]
        /// Reserve stable AVKit transport geometry as gallery navigation fades, so revealing
        /// the gallery does not move the native controls beneath an ongoing interaction.
        private var playerControlInsets = UIEdgeInsets.zero
        private var selectedIndex: Int
        private var viewportSize = CGSize.zero
        private var appeared = false
        private var isVisible = false
        private var presentationHandoffInFlight = false
        private var presentationHandoffGeneration = 0
        private var applicationIsActive = true
        private var isPaging = false
        private var isTransitioning = true
        private var isDraggingToDismiss = false
        private var isChangingViewport = false
        private var dismissalStarted = false
        private var dismissalDelivered = false
        private var isTornDown = false

        private let interactionObserver = ImageDetailVideoInteractionIOS()
        private var videoChromeTask: Task<Void, Never>?
        private var videoChromeHidden = false
        private var chromeTouchActive = false
        private var menuVisible = false
        private var keyboardActive = false
        private var hasKeyboardFocus = false
        private lazy var autoHidingChrome: [UIView] = [
            backButton, titlePill, moreButton, countLabel, previousButton, nextButton,
        ]
        private enum SaveResult {
            case saved(itemID: String, fileName: String, isVideo: Bool)
            case copied
            case failed(String, isVideo: Bool)
        }

        private var saveTask: Task<Void, Never>?
        private var isSaving = false
        private var deferredSaveResult: SaveResult?
        private var feedbackDismissTask: Task<Void, Never>?
        private enum ImageExportAction { case copy, share }
        private var imageExportTask: Task<Void, Never>?
        private var activityController: UIActivityViewController?

        private var isBusy: Bool {
            isSaving || imageExportTask != nil || activityController != nil
        }

        private var canExportSelectedImage: Bool {
            canInteract && !isBusy && viewIfLoaded?.window != nil
                && gallery.items.indices.contains(selectedIndex)
                && gallery.items[selectedIndex].state == .available
                && !gallery.items[selectedIndex].isVideo
        }

        private var canInteract: Bool {
            isVisible && applicationIsActive && !isPaging && !isTransitioning
                && !isDraggingToDismiss
                && !isChangingViewport && !dismissalStarted && !isTornDown
                && activityController == nil
        }

        init(
            gallery: MessageImageGallery, mediaContext: AppMediaContext?,
            onDismiss: @escaping () -> Void
        ) {
            self.gallery = gallery
            self.mediaContext = mediaContext
            self.onDismiss = onDismiss
            selectedIndex = gallery.selectedIndex
            super.init(nibName: nil, bundle: nil)
            modalPresentationCapturesStatusBarAppearance = true
        }

        required init?(coder: NSCoder) { nil }

        func updateGallery(_ updated: MessageImageGallery) {
            guard !isTornDown, updated.id == gallery.id, updated.items != gallery.items else {
                return
            }
            let previous = gallery
            gallery = updated
            saveTask?.cancel()
            saveTask = nil
            isSaving = false
            deferredSaveResult = nil
            cancelImageExport()
            guard isViewLoaded else { return }
            for index in Array(pages.keys) where previous.items[index] != updated.items[index] {
                if let page = pages.removeValue(forKey: index) { removePage(page) }
            }
            updatePageWindow()
            updateChrome()
            view.setNeedsLayout()
        }

        override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
        override var prefersHomeIndicatorAutoHidden: Bool { true }

        // This native viewer owns the responder chain and iPad sharing presentation;
        // SwiftUI commands/ShareLink cannot supply those hooks inside this controller.
        override var canBecomeFirstResponder: Bool { !dismissalStarted && !isTornDown }

        override var keyCommands: [UIKeyCommand]? {
            [
                UIKeyCommand(
                    title: AppLanguage.localized("Copy"), action: #selector(copy(_:)),
                    input: "c", modifierFlags: .command)
            ]
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(copy(_:)) { return canExportSelectedImage }
            return super.canPerformAction(action, withSender: sender)
        }

        override func copy(_ sender: Any?) {
            exportSelectedImage(.copy)
        }

        override func loadView() {
            let root = ImageDetailRootViewIOS()
            root.onEscape = { [weak self] in self?.requestClose() ?? false }
            root.onScroll = { [weak self] in self?.accessibilityPage($0) ?? false }
            root.backgroundColor = .clear
            root.accessibilityViewIsModal = true
            view = root
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            backdrop.backgroundColor = .black
            backdrop.isUserInteractionEnabled = false
            backdrop.alpha = 0
            view.addSubview(backdrop)

            pager.delegate = self
            pager.accessibilityIdentifier = "image-detail-viewport"
            pager.backgroundColor = .clear
            pager.isPagingEnabled = true
            pager.bounces = false
            pager.showsHorizontalScrollIndicator = false
            pager.showsVerticalScrollIndicator = false
            pager.contentInsetAdjustmentBehavior = .never
            pager.panGestureRecognizer.maximumNumberOfTouches = 1
            pager.canBeginPaging = { [weak self] location in
                guard let self, let page = self.pages[self.selectedIndex] else { return false }
                return self.canInteract && page.isAtFit
                    && page.allowsContainerGesture(at: page.convert(location, from: self.pager))
            }
            pager.onAccessibilityScroll = { [weak self] in self?.accessibilityPage($0) ?? false }
            pager.alpha = 0
            view.addSubview(pager)

            chrome.alpha = 0
            view.addSubview(chrome)
            configureButton(
                backButton, symbol: "chevron.backward", label: AppLanguage.localized("Back"),
                action: #selector(backTapped))
            configureTitlePill()
            configureMoreButton()
            configureButton(
                previousButton, symbol: "chevron.left",
                label: AppLanguage.localized("Previous image"),
                action: #selector(previousTapped))
            configureButton(
                nextButton, symbol: "chevron.right", label: AppLanguage.localized("Next image"),
                action: #selector(nextTapped))
            countLabel.textColor = .white
            countLabel.accessibilityIdentifier = "image-detail-position"
            countLabel.font = .preferredFont(forTextStyle: .caption1)
            countLabel.adjustsFontForContentSizeCategory = true
            countLabel.textAlignment = .center
            countLabel.adjustsFontSizeToFitWidth = true
            countLabel.minimumScaleFactor = 0.75
            chrome.addSubview(countLabel)
            configureFeedbackPill()

            dismissPan.delegate = self
            dismissPan.maximumNumberOfTouches = 1
            view.addGestureRecognizer(dismissPan)
            interactionObserver.onBegan = { [weak self] _ in
                guard let self else { return false }
                let consume = self.videoChromeHidden
                self.chromeTouchActive = true
                self.updateVideoChrome(reveal: true)
                return consume
            }
            interactionObserver.onEnded = { [weak self] in
                guard let self else { return }
                self.chromeTouchActive = false
                self.updateVideoChrome()
            }
            interactionObserver.onKeyboardInteraction = { [weak self] in
                guard let self else { return }
                self.keyboardActive = self.interactionObserver.keyboardActive
                self.updateVideoChrome(reveal: true)
            }
            view.addGestureRecognizer(interactionObserver)
            moreButton.onMenuVisibilityChanged = { [weak self] visible in
                guard let self else { return }
                self.menuVisible = visible
                self.updateVideoChrome(reveal: true)
            }
            for name in [
                UIAccessibility.switchControlStatusDidChangeNotification,
                UIAccessibility.assistiveTouchStatusDidChangeNotification,
                UIAccessibility.elementFocusedNotification,
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(accessibilityChanged), name: name, object: nil)
            }
            NotificationCenter.default.addObserver(
                self, selector: #selector(accessibilityChanged),
                name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(accessibilityChanged),
                name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(applicationResignedActive),
                name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(applicationBecameActive),
                name: UIApplication.didBecomeActiveNotification, object: nil)
            updatePageWindow()
            updateChrome()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !isTornDown else { return }
            presentationHandoffGeneration += 1
            presentationHandoffInFlight = false
            isVisible = true
            updatePageStates()
            if activityController == nil { becomeFirstResponder() }
            presentDeferredSaveResultIfNeeded()
            guard !appeared else { return }
            appeared = true
            let show = {
                self.backdrop.alpha = 1
                self.pager.alpha = 1
                self.chrome.alpha = 1
            }
            let finish: (Bool) -> Void = { [weak self] _ in
                guard let self, !self.dismissalStarted, !self.isTornDown else { return }
                self.isTransitioning = false
                self.updatePageStates()
                UIAccessibility.post(notification: .screenChanged, argument: self.backButton)
            }
            if UIAccessibility.isReduceMotionEnabled {
                show()
                finish(true)
            } else {
                UIView.animate(
                    withDuration: 0.2, delay: 0, options: [.curveEaseOut], animations: show,
                    completion: finish)
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            isVisible = false
            resignFirstResponder()
            cancelImageExport()
            if activityController != nil {
                presentationHandoffInFlight = false
                updatePageStates()
                return
            }
            presentationHandoffGeneration += 1
            let generation = presentationHandoffGeneration
            // UIKit reports gallery disappearance before AVKit's full-screen delegate.
            // Keep the existing playback intent through that public transition boundary;
            // the delegate can claim playback before completion, without a compensating
            // play() that could override a pause. Explicit close/background/page-out still
            // stop immediately through their existing state checks.
            guard applicationIsActive, !dismissalStarted, !isBeingDismissed,
                parent?.isBeingDismissed != true, let coordinator = transitionCoordinator
            else {
                presentationHandoffInFlight = false
                updatePageStates()
                return
            }
            presentationHandoffInFlight = true
            updatePageStates()
            let registered = coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                guard let self, self.presentationHandoffGeneration == generation,
                    !self.isTornDown
                else { return }
                self.presentationHandoffInFlight = false
                self.updatePageStates()
            }
            if !registered {
                presentationHandoffInFlight = false
                updatePageStates()
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            let size = view.bounds.size
            backdrop.frame = view.bounds
            chrome.frame = view.bounds
            let resized = viewportSize != size
            if resized {
                viewportSize = size
                pager.bounds.size = size
                pager.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
                pager.contentSize = CGSize(
                    width: size.width * CGFloat(gallery.items.count), height: size.height)
                pager.setContentOffset(
                    CGPoint(x: CGFloat(selectedIndex) * size.width, y: 0), animated: false)
                isPaging = false
            }
            for (index, page) in pages {
                page.frame = CGRect(
                    x: CGFloat(index) * size.width, y: 0, width: size.width, height: size.height)
                if resized { page.layoutIfNeeded() }
            }
            let safe = view.safeAreaInsets
            let leading = max(12, safe.left + 8)
            let trailing = max(12, safe.right + 8)
            let controlSize = CircularHeaderIcon.diameter
            let headerY = safe.top + 8
            let maximumPillWidth = max(
                0, size.width - leading - trailing - (controlSize * 2) - 24)
            let fittingPillSize = titlePill.systemLayoutSizeFitting(
                CGSize(width: maximumPillWidth, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .fittingSizeLevel,
                verticalFittingPriority: .fittingSizeLevel)
            let pillSize = CGSize(
                width: min(maximumPillWidth, max(controlSize, fittingPillSize.width)),
                height: max(controlSize, fittingPillSize.height))
            titlePill.frame = CGRect(
                x: (size.width - pillSize.width) / 2, y: headerY, width: pillSize.width,
                height: pillSize.height)
            let headerBottom = titlePill.frame.maxY
            if let onHeaderLayout, reportedHeaderBottom != headerBottom {
                reportedHeaderBottom = headerBottom
                DispatchQueue.main.async { onHeaderLayout(headerBottom) }
            }
            let buttonY = headerY + (pillSize.height - controlSize) / 2
            backButton.frame = CGRect(
                x: leading, y: buttonY, width: controlSize, height: controlSize)
            moreButton.frame = CGRect(
                x: size.width - trailing - controlSize, y: buttonY, width: controlSize,
                height: controlSize)

            let navigationY = size.height - safe.bottom - 56
            let controlInsets = UIEdgeInsets(
                top: max(0, headerBottom + 8 + playbackClearance - safe.top), left: 0,
                bottom: countLabel.isHidden && previousButton.isHidden ? 0 : 56, right: 0)
            if controlInsets != playerControlInsets {
                playerControlInsets = controlInsets
                for page in pages.values {
                    page.childViewController?.additionalSafeAreaInsets = controlInsets
                }
            }
            countLabel.frame = CGRect(
                x: (size.width - 96) / 2, y: navigationY + 12, width: 96, height: 20)
            let maximumFeedbackWidth = max(0, size.width - safe.left - safe.right - 48)
            let fittingFeedbackSize = feedbackPill.systemLayoutSizeFitting(
                CGSize(
                    width: maximumFeedbackWidth, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .fittingSizeLevel,
                verticalFittingPriority: .fittingSizeLevel)
            let feedbackSize = CGSize(
                width: min(maximumFeedbackWidth, fittingFeedbackSize.width),
                height: fittingFeedbackSize.height)
            feedbackPill.frame = CGRect(
                x: (size.width - feedbackSize.width) / 2,
                y: navigationY - feedbackSize.height - 12,
                width: feedbackSize.width, height: feedbackSize.height)
            previousButton.frame = CGRect(
                x: size.width / 2 - 120, y: navigationY, width: 48, height: 44)
            nextButton.frame = CGRect(
                x: size.width / 2 + 72, y: navigationY, width: 48, height: 44)
            updatePageStates()
        }

        override func didUpdateFocus(
            in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator
        ) {
            super.didUpdateFocus(in: context, with: coordinator)
            hasKeyboardFocus = context.nextFocusedView?.isDescendant(of: view) == true
            updateVideoChrome(reveal: true)
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            keyboardActive = true
            updateVideoChrome(reveal: true)
            if presses.contains(where: { $0.key?.keyCode == .keyboardEscape }), requestClose() {
                return
            }
            super.pressesBegan(presses, with: event)
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            super.pressesEnded(presses, with: event)
            keyboardActive = false
            updateVideoChrome()
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            super.pressesCancelled(presses, with: event)
            keyboardActive = false
            updateVideoChrome()
        }

        override func viewWillTransition(
            to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator
        ) {
            super.viewWillTransition(to: size, with: coordinator)
            guard !dismissalStarted else { return }
            isChangingViewport = true
            dismissPan.isEnabled = false
            isDraggingToDismiss = false
            // UIKit owns the layer's rotation animations; only unwind our drag translation.
            if pager.transform != .identity { pager.transform = .identity }
            backdrop.alpha = 1
            chrome.alpha = 1
            updatePageStates()
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                guard let self, !self.isTornDown else { return }
                self.isChangingViewport = false
                self.dismissPan.isEnabled = true
                self.view.setNeedsLayout()
                self.view.layoutIfNeeded()
                self.updatePageStates()
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func tearDown() {
            guard !isTornDown else { return }
            isTornDown = true
            isVisible = false
            presentationHandoffGeneration += 1
            presentationHandoffInFlight = false
            videoChromeTask?.cancel()
            videoChromeTask = nil
            interactionObserver.onBegan = nil
            interactionObserver.onEnded = nil
            interactionObserver.onKeyboardInteraction = nil
            moreButton.onMenuVisibilityChanged = nil
            saveTask?.cancel()
            saveTask = nil
            deferredSaveResult = nil
            cancelImageExport()
            resignFirstResponder()
            activityController?.dismiss(animated: false)
            activityController = nil
            feedbackDismissTask?.cancel()
            feedbackDismissTask = nil
            NotificationCenter.default.removeObserver(self)
            guard isViewLoaded else { return }
            view.layer.removeAllAnimations()
            backdrop.layer.removeAllAnimations()
            pager.layer.removeAllAnimations()
            chrome.layer.removeAllAnimations()
            pager.delegate = nil
            pager.canBeginPaging = nil
            pager.onAccessibilityScroll = nil
            dismissPan.isEnabled = false
            for page in pages.values { removePage(page) }
            pages.removeAll()
        }

        private func removePage(_ page: any ImageDetailPageContentIOS) {
            page.tearDown()
            let child = page.childViewController
            child?.willMove(toParent: nil)
            page.removeFromSuperview()
            child?.removeFromParent()
        }

        // UIKit's native glass APIs begin in iOS 26; earlier systems use standard button
        // configuration and the title pill's system material rather than imitating glass.

        private func configureButton(
            _ button: UIButton, symbol: String, label: String, action: Selector
        ) {
            var configuration: UIButton.Configuration
            if #available(iOS 26.0, *) {
                configuration = .glass()
            } else {
                configuration = .filled()
                configuration.baseBackgroundColor = UIColor(white: 0.16, alpha: 0.85)
            }
            configuration.image = UIImage(
                systemName: symbol,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
            configuration.baseForegroundColor = .white
            configuration.cornerStyle = .capsule
            button.configuration = configuration
            button.accessibilityLabel = label
            button.addTarget(self, action: action, for: .touchUpInside)
            chrome.addSubview(button)
        }

        private func configureTitlePill() {
            if #available(iOS 26.0, *) {
                titlePill.effect = UIGlassEffect(style: .regular)
            } else {
                titlePill.effect = UIBlurEffect(style: .systemMaterialDark)
            }
            titlePill.clipsToBounds = true
            titlePill.layer.cornerRadius = 22
            titlePill.isAccessibilityElement = true

            titleLabel.font = .preferredFont(forTextStyle: .headline)
            titleLabel.adjustsFontForContentSizeCategory = true
            titleLabel.textColor = .white
            titleLabel.textAlignment = .center
            titleLabel.numberOfLines = 1
            titleLabel.adjustsFontSizeToFitWidth = true
            titleLabel.minimumScaleFactor = 0.75

            sentAtLabel.font = .preferredFont(forTextStyle: .subheadline)
            sentAtLabel.adjustsFontForContentSizeCategory = true
            sentAtLabel.textColor = UIColor.white.withAlphaComponent(0.8)
            sentAtLabel.textAlignment = .center
            sentAtLabel.numberOfLines = 1
            sentAtLabel.adjustsFontSizeToFitWidth = true
            sentAtLabel.minimumScaleFactor = 0.75

            let labels = UIStackView(arrangedSubviews: [titleLabel, sentAtLabel])
            labels.axis = .vertical
            labels.alignment = .fill
            labels.spacing = 2
            labels.translatesAutoresizingMaskIntoConstraints = false
            titlePill.contentView.addSubview(labels)
            NSLayoutConstraint.activate([
                labels.leadingAnchor.constraint(
                    equalTo: titlePill.contentView.leadingAnchor, constant: 14),
                labels.trailingAnchor.constraint(
                    equalTo: titlePill.contentView.trailingAnchor, constant: -14),
                labels.topAnchor.constraint(equalTo: titlePill.contentView.topAnchor, constant: 7),
                labels.bottomAnchor.constraint(
                    equalTo: titlePill.contentView.bottomAnchor, constant: -7),
            ])
            chrome.addSubview(titlePill)
        }

        private func configureMoreButton() {
            // Resolved on each open so the title follows the selected page's media type.
            moreButton.menu = UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    guard let self, self.gallery.items.indices.contains(self.selectedIndex),
                        self.gallery.items[self.selectedIndex].state == .available
                    else {
                        completion([])
                        return
                    }
                    let item = self.gallery.items[self.selectedIndex]
                    let isVideo = item.isVideo
                    var actions: [UIMenuElement] = []
                    if let videoPage = self.pages[self.selectedIndex] as? ImageDetailVideoPageIOS {
                        actions.append(videoPage.makeLoopAction())
                        if let lease = videoPage.fileLease {
                            actions.append(
                                UIAction(
                                    title: AppLanguage.localized("Share"),
                                    image: UIImage(systemName: "square.and.arrow.up")
                                ) { [weak self] _ in
                                    guard let self, self.gallery.items[self.selectedIndex] == item,
                                        let provider = NSItemProvider(contentsOf: lease.url)
                                    else { return }
                                    provider.suggestedName =
                                        (item.fileName as NSString).lastPathComponent
                                    self.presentImageShare(
                                        UIActivityItemsConfiguration(itemProviders: [provider]))
                                })
                        }
                    }
                    actions.append(
                        UIAction(
                            title: isVideo
                                ? AppLanguage.localized("Save Video")
                                : AppLanguage.localized("Save Image"),
                            image: UIImage(systemName: "square.and.arrow.down")
                        ) { [weak self] _ in
                            self?.saveSelectedItem()
                        })
                    if !isVideo {
                        let attributes: UIMenuElement.Attributes =
                            self.canExportSelectedImage ? [] : [.disabled]
                        actions.append(
                            UIAction(
                                title: AppLanguage.localized("Copy"),
                                image: UIImage(systemName: "doc.on.doc"), attributes: attributes
                            ) { [weak self] _ in
                                self?.exportSelectedImage(.copy, expectedItem: item)
                            })
                        actions.append(
                            UIAction(
                                title: AppLanguage.localized("Share"),
                                image: UIImage(systemName: "square.and.arrow.up"),
                                attributes: attributes
                            ) { [weak self] _ in
                                self?.exportSelectedImage(.share, expectedItem: item)
                            })
                    }
                    completion(actions)
                }
            ])
            moreButton.showsMenuAsPrimaryAction = true
            chrome.addSubview(moreButton)
            updateMoreButtonConfiguration()
        }

        private func updateMoreButtonConfiguration() {
            var configuration: UIButton.Configuration
            if #available(iOS 26.0, *) {
                configuration = .glass()
            } else {
                configuration = .filled()
                configuration.baseBackgroundColor = UIColor(white: 0.16, alpha: 0.85)
            }
            configuration.image = UIImage(
                systemName: "ellipsis",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
            configuration.baseForegroundColor = .white
            configuration.cornerStyle = .capsule
            moreButton.configuration = configuration
            moreButton.accessibilityLabel = AppLanguage.localized("More actions")
        }

        private func configureFeedbackPill() {
            feedbackPill.clipsToBounds = true
            feedbackPill.layer.cornerRadius = 18
            feedbackPill.alpha = 0
            feedbackPill.isAccessibilityElement = true
            feedbackPill.accessibilityElementsHidden = true
            feedbackLabel.font = .preferredFont(forTextStyle: .body)
            feedbackLabel.adjustsFontForContentSizeCategory = true
            feedbackLabel.textColor = .white
            feedbackLabel.textAlignment = .center
            feedbackLabel.numberOfLines = 2
            feedbackLabel.translatesAutoresizingMaskIntoConstraints = false
            feedbackPill.contentView.addSubview(feedbackLabel)
            NSLayoutConstraint.activate([
                feedbackLabel.leadingAnchor.constraint(
                    equalTo: feedbackPill.contentView.leadingAnchor, constant: 16),
                feedbackLabel.trailingAnchor.constraint(
                    equalTo: feedbackPill.contentView.trailingAnchor, constant: -16),
                feedbackLabel.topAnchor.constraint(
                    equalTo: feedbackPill.contentView.topAnchor, constant: 10),
                feedbackLabel.bottomAnchor.constraint(
                    equalTo: feedbackPill.contentView.bottomAnchor, constant: -10),
            ])
            chrome.addSubview(feedbackPill)
        }

        private func updatePageWindow() {
            let lower = max(0, selectedIndex - 1)
            let upper = min(gallery.items.count - 1, selectedIndex + 1)
            for index in Array(pages.keys) where index < lower || index > upper {
                if let page = pages.removeValue(forKey: index) { removePage(page) }
            }
            for index in lower...upper where pages[index] == nil {
                let item = gallery.items[index]
                let page: any ImageDetailPageContentIOS
                let userInitiated = index == gallery.selectedIndex
                if item.isVideo, item.state == .available {
                    let videoPage = ImageDetailVideoPageIOS(
                        item: item, mediaContext: mediaContext, userInitiated: userInitiated)
                    videoPage.onPlaybackChanged = { [weak self] in
                        guard let self, self.selectedIndex == index else { return }
                        self.updateVideoChrome()
                    }
                    videoPage.onFullScreenChromeChanged = { [weak self] in
                        guard let self, self.selectedIndex == index else { return }
                        self.updateVideoChrome()
                    }
                    page = videoPage
                } else {
                    let imagePage = ImageDetailImagePageIOS(
                        item: item, mediaContext: mediaContext, userInitiated: userInitiated)
                    imagePage.onZoomChanged = { [weak self] in self?.updatePageStates() }
                    page = imagePage
                }
                page.mayInteract = { [weak self] in
                    guard let self else { return false }
                    return self.canInteract && self.selectedIndex == index
                }
                page.frame = CGRect(
                    x: CGFloat(index) * viewportSize.width, y: 0, width: viewportSize.width,
                    height: viewportSize.height)
                if let child = page.childViewController {
                    child.additionalSafeAreaInsets = playerControlInsets
                    addChild(child)
                    pager.addSubview(page)
                    child.didMove(toParent: self)
                } else {
                    pager.addSubview(page)
                }
                pages[index] = page
            }
            updatePageStates()
        }

        private func updatePageStates() {
            guard isViewLoaded, !isTornDown else { return }
            let currentIsFit = pages[selectedIndex]?.isAtFit ?? true
            pager.isScrollEnabled =
                canInteract && currentIsFit || isPaging && !isChangingViewport && !dismissalStarted
            for (index, page) in pages {
                let intersectsViewport =
                    page.frame.intersects(pager.bounds) && viewportSize.width > 0
                let visible =
                    (isVisible || presentationHandoffInFlight) && applicationIsActive
                    && !dismissalStarted && intersectsViewport
                page.setPresentation(
                    visible: visible,
                    selected: index == selectedIndex,
                    interactive: canInteract && index == selectedIndex,
                    animating: visible && canInteract && index == selectedIndex
                        && !UIAccessibility.isReduceMotionEnabled
                )
                page.accessibilityElementsHidden = index != selectedIndex
            }
            backButton.isEnabled = canInteract
            moreButton.isEnabled =
                canInteract && !isBusy && gallery.items[selectedIndex].state == .available
            previousButton.isEnabled = canInteract && currentIsFit && selectedIndex > 0
            nextButton.isEnabled =
                canInteract && currentIsFit && selectedIndex + 1 < gallery.items.count
            updateVideoChrome()
        }

        private func updateChrome() {
            let conversationTitle = gallery.conversationTitle?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let selectedIsVideo =
                gallery.items.indices.contains(selectedIndex)
                && gallery.items[selectedIndex].isVideo
            titleLabel.text =
                conversationTitle?.isEmpty == false
                ? conversationTitle
                : selectedIsVideo ? AppLanguage.localized("Video") : AppLanguage.localized("Image")
            let sentAtText = gallery.sentAt?.formatted(
                .dateTime.year().month(.abbreviated).day().hour().minute().locale(
                    AppLanguage.selected.locale))
            sentAtLabel.text = sentAtText
            sentAtLabel.isHidden = sentAtText == nil
            titlePill.accessibilityLabel = [titleLabel.text, sentAtText]
                .compactMap { $0 }
                .joined(separator: ", ")

            countLabel.text = AppLanguage.localized(
                "\(selectedIndex + 1) of \(gallery.items.count)")
            countLabel.accessibilityLabel = AppLanguage.localized("Image")
            countLabel.accessibilityValue = countLabel.text
            let hasMultipleImages = gallery.items.count > 1
            countLabel.isHidden = !hasMultipleImages
            countLabel.isAccessibilityElement = hasMultipleImages
            let showsPagingButtons = UIAccessibility.isVoiceOverRunning && hasMultipleImages
            previousButton.isHidden = !showsPagingButtons
            nextButton.isHidden = !showsPagingButtons
            updateMoreButtonConfiguration()
            updatePageStates()
            updateVideoChrome(reveal: true)
        }

        private var canHideVideoChrome: Bool {
            canInteract && (pages[selectedIndex] as? ImageDetailVideoPageIOS)?.isPlaying == true
                && !chromeTouchActive && !menuVisible && !keyboardActive && !hasKeyboardFocus
                && !isBusy && feedbackDismissTask == nil
                && !ImageDetailVideoPageIOS.accessibilityKeepsChromeVisible
        }

        private func updateVideoChrome(reveal: Bool = false) {
            if let hidden = (pages[selectedIndex] as? ImageDetailVideoPageIOS)?
                .fullScreenNavigationHidden
            {
                // AVKit presents another controller, so canInteract is false during
                // fullscreen playback. Follow its page's chrome state instead of
                // treating that presentation as a reason to keep gallery navigation up.
                videoChromeTask?.cancel()
                videoChromeTask = nil
                setVideoChromeHidden(hidden)
                return
            }
            if reveal || !canHideVideoChrome {
                videoChromeTask?.cancel()
                videoChromeTask = nil
                setVideoChromeHidden(false)
            }
            guard canHideVideoChrome, !videoChromeHidden, videoChromeTask == nil else { return }
            videoChromeTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.videoChromeTask = nil
                guard self.canHideVideoChrome else { return }
                guard self.presentedViewController == nil,
                    self.pages[self.selectedIndex]?.childViewController?.presentedViewController
                        == nil
                else {
                    self.updateVideoChrome()
                    return
                }
                self.setVideoChromeHidden(true)
            }
        }

        private func setVideoChromeHidden(_ hidden: Bool) {
            guard videoChromeHidden != hidden else { return }
            videoChromeHidden = hidden
            for element in autoHidingChrome {
                element.isUserInteractionEnabled = !hidden
                element.accessibilityElementsHidden = hidden
            }
            let change = {
                for element in self.autoHidingChrome { element.alpha = hidden ? 0 : 1 }
            }
            if UIAccessibility.isReduceMotionEnabled || !isVisible {
                change()
            } else {
                UIView.animate(
                    withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseOut],
                    animations: change)
            }
        }

        @objc private func accessibilityChanged() {
            updateChrome()
            updateVideoChrome(reveal: true)
        }
        @objc private func applicationResignedActive() {
            applicationIsActive = false
            updatePageStates()
        }
        @objc private func applicationBecameActive() {
            applicationIsActive = true
            updatePageStates()
            presentDeferredSaveResultIfNeeded()
        }
        @objc private func backTapped() { _ = requestClose() }
        @objc private func previousTapped() { _ = goToPage(selectedIndex - 1) }
        @objc private func nextTapped() { _ = goToPage(selectedIndex + 1) }

        private func saveSelectedItem() {
            guard !isBusy, canInteract, gallery.items.indices.contains(selectedIndex) else {
                return
            }
            let item = gallery.items[selectedIndex]
            guard item.state == .available else { return }
            isSaving = true
            updateMoreButtonConfiguration()
            updatePageStates()

            saveTask = Task { [weak self, mediaContext] in
                do {
                    let saved = try await ImageDetailSave.save(item, mediaContext: mediaContext)
                    guard !Task.isCancelled else { return }
                    self?.finishSaving(
                        saved
                            ? .saved(
                                itemID: item.id, fileName: item.fileName, isVideo: item.isVideo)
                            : nil)
                } catch is CancellationError {
                    guard !Task.isCancelled else { return }
                    self?.finishSaving(nil)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.finishSaving(
                        .failed(error.localizedDescription, isVideo: item.isVideo))
                }
            }
        }

        private func cancelImageExport() {
            imageExportTask?.cancel()
            imageExportTask = nil
        }

        private func exportSelectedImage(
            _ action: ImageExportAction, expectedItem: MessageImageItem? = nil
        ) {
            guard canExportSelectedImage else { return }
            let item = gallery.items[selectedIndex]
            guard expectedItem == nil || expectedItem == item else { return }
            let index = selectedIndex
            imageExportTask = Task { [weak self, mediaContext] in
                do {
                    let export = try await ImageDetailImageExport.prepare(
                        from: item, mediaContext: mediaContext)
                    guard !Task.isCancelled, let self else { return }
                    guard self.canInteract, self.selectedIndex == index,
                        self.viewIfLoaded?.window != nil,
                        self.gallery.items.indices.contains(index),
                        self.gallery.items[index] == item
                    else {
                        self.cancelImageExport()
                        self.updatePageStates()
                        return
                    }
                    switch action {
                    case .copy:
                        try export.copyToPasteboard()
                        self.imageExportTask = nil
                        self.updatePageStates()
                        self.presentSaveResult(.copied)
                    case .share:
                        let configuration = UIActivityItemsConfiguration(
                            itemProviders: [export.makeItemProvider()])
                        self.imageExportTask = nil
                        self.presentImageShare(configuration)
                    }
                } catch is CancellationError {
                    guard !Task.isCancelled, let self else { return }
                    self.imageExportTask = nil
                    self.updatePageStates()
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.imageExportTask = nil
                    self.updatePageStates()
                    self.presentSaveResult(.failed(error.localizedDescription, isVideo: false))
                }
            }
            updatePageStates()
        }

        private func presentImageShare(_ configuration: UIActivityItemsConfiguration) {
            // UIKit must own system sharing and its iPad popover anchor within this
            // existing native viewer; SwiftUI ShareLink cannot present from its chrome.
            guard canInteract, presentedViewController == nil else {
                updatePageStates()
                return
            }
            let activity = UIActivityViewController(activityItemsConfiguration: configuration)
            activityController = activity
            activity.popoverPresentationController?.sourceView = moreButton
            activity.popoverPresentationController?.sourceRect = moreButton.bounds
            activity.completionWithItemsHandler = { [weak self, weak activity] _, _, _, error in
                Task { @MainActor [weak self, weak activity] in
                    guard let self, let activity else { return }
                    let finish = { [weak self, weak activity] in
                        guard let activity else { return }
                        self?.finishImageShare(activity, error: error)
                    }
                    if activity.presentingViewController != nil {
                        activity.dismiss(animated: true, completion: finish)
                    } else {
                        finish()
                    }
                }
            }
            resignFirstResponder()
            updatePageStates()
            updateVideoChrome(reveal: true)
            present(activity, animated: true)
            activity.presentationController?.delegate = self
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard
                let activity = presentationController.presentedViewController
                    as? UIActivityViewController
            else { return }
            finishImageShare(activity)
        }

        private func finishImageShare(_ activity: UIActivityViewController, error: Error? = nil) {
            guard activityController === activity else { return }
            activityController = nil
            guard !isTornDown, !dismissalStarted else { return }
            isVisible = viewIfLoaded?.window != nil
            becomeFirstResponder()
            updatePageStates()
            updateVideoChrome(reveal: true)
            if let error {
                presentSaveResult(
                    .failed(
                        error.localizedDescription, isVideo: gallery.items[selectedIndex].isVideo))
            }
            presentDeferredSaveResultIfNeeded()
        }

        private func finishSaving(_ result: SaveResult?) {
            guard !isTornDown else { return }
            isSaving = false
            saveTask = nil
            updateMoreButtonConfiguration()
            updatePageStates()
            guard let result else { return }
            presentSaveResult(result)
        }

        private func presentDeferredSaveResultIfNeeded() {
            guard let deferredSaveResult else { return }
            self.deferredSaveResult = nil
            presentSaveResult(deferredSaveResult)
        }

        private func presentSaveResult(_ result: SaveResult) {
            guard !isTornDown, isVisible, applicationIsActive, view.window != nil else {
                deferredSaveResult = result
                return
            }

            switch result {
            case .copied:
                showFeedbackToast(AppLanguage.localized("Copied"))
            case .saved(let itemID, let fileName, let isVideo):
                let isCurrentItem = gallery.items[selectedIndex].id == itemID
                showFeedbackToast(
                    !isCurrentItem
                        ? AppLanguage.localized("Saved \(fileName)")
                        : isVideo
                            ? AppLanguage.localized("Video saved")
                            : AppLanguage.localized("Image saved"))
            case .failed(let failure, let isVideo):
                showFeedbackToast(
                    !failure.isEmpty
                        ? failure
                        : isVideo
                            ? AppLanguage.localized(
                                "The video couldn’t be saved. Please try again.")
                            : AppLanguage.localized(
                                "The image couldn’t be saved. Please try again."))
            }
        }

        private func showFeedbackToast(_ message: String) {
            guard isViewLoaded else { return }
            feedbackDismissTask?.cancel()
            feedbackLabel.text = message
            feedbackPill.accessibilityLabel = message
            feedbackPill.accessibilityElementsHidden = false
            view.setNeedsLayout()
            view.layoutIfNeeded()

            updateVideoChrome(reveal: true)
            let show = { self.feedbackPill.alpha = 1 }
            if UIAccessibility.isReduceMotionEnabled {
                show()
            } else {
                UIView.animate(
                    withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseOut],
                    animations: show)
            }
            UIAccessibility.post(notification: .announcement, argument: message)
            feedbackDismissTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.hideFeedbackToast()
            }
        }

        private func hideFeedbackToast() {
            guard !isTornDown else { return }
            feedbackDismissTask = nil
            feedbackPill.accessibilityElementsHidden = true
            updateVideoChrome()
            let hide = { self.feedbackPill.alpha = 0 }
            if UIAccessibility.isReduceMotionEnabled {
                hide()
            } else {
                UIView.animate(
                    withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseIn],
                    animations: hide)
            }
        }

        private func accessibilityPage(_ direction: UIAccessibilityScrollDirection) -> Bool {
            switch direction {
            case .left: return goToPage(selectedIndex + 1)
            case .right: return goToPage(selectedIndex - 1)
            default: return false
            }
        }

        @discardableResult
        private func requestClose() -> Bool {
            guard canInteract else { return false }
            dismissGallery(downward: false)
            return true
        }

        @discardableResult
        private func goToPage(_ index: Int) -> Bool {
            guard canInteract, pages[selectedIndex]?.isAtFit == true,
                gallery.items.indices.contains(index), index != selectedIndex
            else { return false }
            cancelImageExport()
            isPaging = true
            updatePageStates()
            pager.setContentOffset(
                CGPoint(x: CGFloat(index) * viewportSize.width, y: 0),
                animated: !UIAccessibility.isReduceMotionEnabled)
            if UIAccessibility.isReduceMotionEnabled { finishPaging() }
            return true
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isPaging = true
            cancelImageExport()
            updatePageStates()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if isPaging { updatePageStates() }
        }

        func scrollViewWillEndDragging(
            _ scrollView: UIScrollView, withVelocity velocity: CGPoint,
            targetContentOffset: UnsafeMutablePointer<CGPoint>
        ) {
            guard viewportSize.width > 0 else { return }
            let proposed = Int((targetContentOffset.pointee.x / viewportSize.width).rounded())
            let index = min(
                min(gallery.items.count - 1, selectedIndex + 1),
                max(max(0, selectedIndex - 1), proposed))
            targetContentOffset.pointee = CGPoint(x: CGFloat(index) * viewportSize.width, y: 0)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishPaging() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishPaging() }
        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { finishPaging() }

        private func finishPaging() {
            guard !isTornDown, viewportSize.width > 0 else { return }
            let previousIndex = selectedIndex
            selectedIndex = min(
                gallery.items.count - 1,
                max(0, Int((pager.contentOffset.x / viewportSize.width).rounded())))
            isPaging = false
            updatePageWindow()
            updateChrome()
            if selectedIndex != previousIndex {
                UIAccessibility.post(notification: .pageScrolled, argument: countLabel.text)
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dismissPan else { return true }
            guard canInteract, let page = pages[selectedIndex], page.isAtFit,
                !pager.isDragging, !pager.isDecelerating,
                page.allowsContainerGesture(
                    at: page.convert(dismissPan.startLocation(in: view), from: view))
            else { return false }
            let velocity = dismissPan.velocity(in: view)
            return velocity.y > 0 && velocity.y > abs(velocity.x) * 1.15
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch
        ) -> Bool {
            var touchedView = touch.view
            while let current = touchedView {
                if current is UIControl { return false }
                touchedView = current.superview
            }
            return true
        }

        @objc private func dragToDismiss(_ gesture: UIPanGestureRecognizer) {
            guard !isChangingViewport, !dismissalStarted, !isTornDown else { return }
            let translation = gesture.translation(in: view)
            switch gesture.state {
            case .began:
                isDraggingToDismiss = true
                updatePageStates()
                applyDismissalTranslation(translation)
            case .changed:
                applyDismissalTranslation(translation)
            case .ended:
                let distance = max(0, translation.y)
                let velocity = gesture.velocity(in: view)
                if distance > min(180, view.bounds.height * 0.22)
                    || distance > 44 && velocity.y > 850 && velocity.y > abs(velocity.x)
                {
                    dismissGallery(downward: true)
                } else {
                    cancelInteractiveDismissal()
                }
            case .cancelled, .failed:
                if isDraggingToDismiss { cancelInteractiveDismissal() }
            default: break
            }
        }

        private func applyDismissalTranslation(_ translation: CGPoint) {
            let distance = max(0, translation.y)
            let progress = min(1, distance / max(1, view.bounds.height * 0.65))
            if !UIAccessibility.isReduceMotionEnabled {
                pager.transform = CGAffineTransform(translationX: translation.x * 0.2, y: distance)
            }
            backdrop.alpha = 1 - progress
            chrome.alpha = 1 - min(1, progress * 2)
        }

        private func cancelInteractiveDismissal() {
            isTransitioning = true
            isDraggingToDismiss = false
            let restore = {
                self.pager.transform = .identity
                self.backdrop.alpha = 1
                self.chrome.alpha = 1
            }
            let finish: (Bool) -> Void = { [weak self] _ in
                guard let self, !self.dismissalStarted, !self.isTornDown else { return }
                self.isTransitioning = false
                self.updatePageStates()
            }
            if UIAccessibility.isReduceMotionEnabled {
                restore()
                finish(true)
            } else {
                UIView.animate(
                    withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.9,
                    initialSpringVelocity: 0, options: [.beginFromCurrentState, .curveEaseOut],
                    animations: restore, completion: finish)
            }
        }

        private func dismissGallery(downward: Bool) {
            guard !dismissalStarted, !isTornDown else { return }
            dismissalStarted = true
            cancelImageExport()
            resignFirstResponder()
            isTransitioning = true
            isDraggingToDismiss = false
            updatePageStates()
            let hide = {
                self.backdrop.alpha = 0
                self.chrome.alpha = 0
                self.pager.alpha = 0
                if downward {
                    self.pager.transform = CGAffineTransform(
                        translationX: self.pager.transform.tx, y: self.view.bounds.height)
                }
            }
            let finish: (Bool) -> Void = { [weak self] _ in
                guard let self, !self.dismissalDelivered, !self.isTornDown else { return }
                self.dismissalDelivered = true
                self.tearDown()
                self.onDismiss()
            }
            if UIAccessibility.isReduceMotionEnabled {
                hide()
                finish(true)
            } else {
                UIView.animate(
                    withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseOut],
                    animations: hide, completion: finish)
            }
        }
    }

    /// A pager page: the zoomable image page or the AVKit video page.
    @MainActor
    protocol ImageDetailPageContentIOS: UIView {
        var isAtFit: Bool { get }
        var mayInteract: (() -> Bool)? { get set }
        /// A controller the viewer contains while the page is installed.
        var childViewController: UIViewController? { get }
        /// `selected` is the settled page; `interactive` also excludes transient paging,
        /// dismissal drags and viewport changes.
        func setPresentation(visible: Bool, selected: Bool, interactive: Bool, animating: Bool)
        /// Whether paging or drag-to-dismiss may start at `point` (page coordinates).
        func allowsContainerGesture(at point: CGPoint) -> Bool
        func tearDown()
    }

    extension UIPanGestureRecognizer {
        /// The touch-down point, since recognition happens after the touch has moved.
        fileprivate func startLocation(in view: UIView) -> CGPoint {
            let location = self.location(in: view)
            let translation = self.translation(in: view)
            return CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        }
    }

    @MainActor
    private final class ImageDetailRootViewIOS: UIView {
        var onEscape: (() -> Bool)?
        var onScroll: ((UIAccessibilityScrollDirection) -> Bool)?

        override func accessibilityPerformEscape() -> Bool { onEscape?() ?? false }
        override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
            onScroll?(direction) ?? false
        }
    }

    @MainActor
    private final class ImageDetailChromeIOS: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            return hit === self ? nil : hit
        }
    }

    /// Keep our navigation visible for the entire menu session, not just its opening tap.
    @MainActor
    private final class ImageDetailMenuButtonIOS: UIButton {
        var onMenuVisibilityChanged: ((Bool) -> Void)?

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willDisplayMenuFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            super.contextMenuInteraction(
                interaction, willDisplayMenuFor: configuration, animator: animator)
            onMenuVisibilityChanged?(true)
        }

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willEndFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            if let animator {
                animator.addCompletion { [weak self] in self?.onMenuVisibilityChanged?(false) }
            } else {
                onMenuVisibilityChanged?(false)
            }
        }
    }

    @MainActor
    private final class ImageDetailPagerIOS: UIScrollView {
        var canBeginPaging: ((CGPoint) -> Bool)?
        var onAccessibilityScroll: ((UIAccessibilityScrollDirection) -> Bool)?

        override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
            onAccessibilityScroll?(direction) ?? false
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool
        {
            if gestureRecognizer === panGestureRecognizer {
                let velocity = panGestureRecognizer.velocity(in: self)
                guard canBeginPaging?(panGestureRecognizer.startLocation(in: self)) == true,
                    abs(velocity.x) > abs(velocity.y)
                else {
                    return false
                }
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
    }

    @MainActor
    private final class ImageDetailZoomScrollViewIOS: UIScrollView {
        var mayInteract: (() -> Bool)?

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool
        {
            if gestureRecognizer === panGestureRecognizer {
                guard mayInteract?() == true,
                    zoomScale > minimumZoomScale + 0.01 || pinchGestureRecognizer?.state == .began
                        || pinchGestureRecognizer?.state == .changed
                else { return false }
            } else if gestureRecognizer === pinchGestureRecognizer, mayInteract?() != true {
                return false
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
    }

    @MainActor
    private final class ImageDetailImagePageIOS: UIView, UIScrollViewDelegate,
        ImageDetailPageContentIOS
    {
        private let item: MessageImageItem
        private let mediaContext: AppMediaContext?
        private var userInitiated: Bool
        private let loader = ImageDetailImageLoader()
        private let scrollView = ImageDetailZoomScrollViewIOS()
        private let imageCanvas = UIView()
        private let stillImage = UIImageView()
        private var animatedImage: AnimatedImageView?
        private let spinner = UIActivityIndicatorView(style: .large)
        private let errorLabel = UILabel()
        private let retryButton = UIButton(type: .system)
        private lazy var doubleTap = UITapGestureRecognizer(
            target: self, action: #selector(doubleTapped(_:)))
        private var observation: AnyCancellable?
        private var installedImage: UIImage?
        private var laidOutSize = CGSize.zero
        private var visible = false
        private var interactive = false
        private var animationsAllowed = false
        private var requested = false
        private var failed = false
        private var loading = false
        private var layingOutImage = false
        private var zoomAnimationRunning = false
        private var tornDown = false
        var onZoomChanged: (() -> Void)?
        var mayInteract: (() -> Bool)?

        var isAtFit: Bool {
            !zoomAnimationRunning && !scrollView.isZooming && !scrollView.isZoomBouncing
                && scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
        }

        init(item: MessageImageItem, mediaContext: AppMediaContext?, userInitiated: Bool) {
            self.item = item
            self.mediaContext = mediaContext
            self.userInitiated = userInitiated
            super.init(frame: .zero)
            clipsToBounds = true
            scrollView.delegate = self
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.minimumZoomScale = 1
            scrollView.maximumZoomScale = 5
            scrollView.bouncesZoom = true
            scrollView.decelerationRate = .fast
            scrollView.mayInteract = { [weak self] in
                self?.interactive == true && self?.installedImage != nil
            }
            addSubview(scrollView)
            imageCanvas.isAccessibilityElement = true
            imageCanvas.accessibilityTraits = .image
            imageCanvas.accessibilityLabel =
                item.fileName.isEmpty ? AppLanguage.localized("Image") : item.fileName
            imageCanvas.accessibilityHint = AppLanguage.localized("Pinch or double-tap to zoom.")
            scrollView.addSubview(imageCanvas)
            stillImage.contentMode = .scaleToFill
            imageCanvas.addSubview(stillImage)
            doubleTap.numberOfTapsRequired = 2
            scrollView.addGestureRecognizer(doubleTap)
            spinner.color = .white
            spinner.hidesWhenStopped = true
            addSubview(spinner)
            errorLabel.text = AppLanguage.localized("Unable to load image")
            errorLabel.font = .preferredFont(forTextStyle: .body)
            errorLabel.adjustsFontForContentSizeCategory = true
            errorLabel.textColor = .white
            errorLabel.textAlignment = .center
            errorLabel.numberOfLines = 0
            errorLabel.isHidden = true
            addSubview(errorLabel)
            var retryConfiguration = UIButton.Configuration.filled()
            retryConfiguration.title = AppLanguage.localized("Retry")
            retryConfiguration.baseBackgroundColor = .darkGray
            retryConfiguration.baseForegroundColor = .white
            retryConfiguration.cornerStyle = .capsule
            retryButton.configuration = retryConfiguration
            retryButton.addTarget(self, action: #selector(retry), for: .touchUpInside)
            retryButton.isHidden = true
            addSubview(retryButton)
            observation = Publishers.CombineLatest3(
                loader.$image, loader.$isLoading, loader.$failure
            )
            .sink { [weak self] image, loading, failure in
                self?.render(image: image, loading: loading, failure: failure)
            }
        }

        required init?(coder: NSCoder) { nil }

        var childViewController: UIViewController? { nil }

        func allowsContainerGesture(at point: CGPoint) -> Bool { true }

        func setPresentation(visible: Bool, selected _: Bool, interactive: Bool, animating: Bool) {
            guard !tornDown else { return }
            self.visible = visible
            self.interactive = interactive
            animationsAllowed = animating
            doubleTap.isEnabled = interactive && installedImage != nil && !zoomAnimationRunning
            retryButton.isEnabled = interactive
            // Do not toggle an active pinch recognizer while its zoom callback updates the pager.
            if scrollView.pinchGestureRecognizer?.state != .began
                && scrollView.pinchGestureRecognizer?.state != .changed
            {
                scrollView.pinchGestureRecognizer?.isEnabled = interactive && installedImage != nil
            }
            if visible, !requested, item.state == .available {
                requested = true
                loader.load(item, mediaContext: mediaContext, userInitiated: userInitiated)
            } else if !visible, loading {
                requested = false
                loader.cancel()
            }
            updateLoadingChrome()
            updateAnimation()
        }

        func tearDown() {
            guard !tornDown else { return }
            tornDown = true
            observation?.cancel()
            observation = nil
            loader.cancel()
            scrollView.delegate = nil
            scrollView.mayInteract = nil
            scrollView.layer.removeAllAnimations()
            animatedImage?.stopAnimating()
            animatedImage?.image = nil
            stillImage.stopAnimating()
            stillImage.animationImages = nil
            stillImage.image = nil
            installedImage = nil
            spinner.stopAnimating()
            onZoomChanged = nil
            mayInteract = nil
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            scrollView.frame = bounds
            if laidOutSize != bounds.size {
                laidOutSize = bounds.size
                layoutImageAtFit()
            }
            spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
            let labelWidth = max(0, min(360, bounds.width - 48))
            let labelSize = errorLabel.sizeThatFits(
                CGSize(width: labelWidth, height: .greatestFiniteMagnitude))
            errorLabel.frame = CGRect(
                x: (bounds.width - labelWidth) / 2, y: bounds.midY - labelSize.height - 12,
                width: labelWidth, height: labelSize.height)
            retryButton.frame = CGRect(
                x: bounds.midX - 60, y: bounds.midY + 8, width: 120, height: 48)
        }

        private func render(
            image: UIImage?, loading: Bool, failure: ImageDetailImageLoader.Failure?
        ) {
            guard !tornDown else { return }
            self.loading = loading
            failed = failure != nil
            errorLabel.text =
                item.state == .unavailable
                ? AppLanguage.localized("Attachment unavailable")
                : AppLanguage.localized(
                    failure == .notDownloaded ? "Media not downloaded" : "Unable to load image")
            retryButton.configuration?.title = AppLanguage.localized(
                failure == .notDownloaded ? "Download" : "Retry")
            setNeedsLayout()
            if let image, installedImage !== image {
                installedImage = image
                stillImage.image = image.images?.first ?? image
                imageCanvas.isHidden = false
                layoutImageAtFit()
                doubleTap.isEnabled = interactive && !zoomAnimationRunning
                scrollView.pinchGestureRecognizer?.isEnabled = interactive
            }
            updateLoadingChrome()
            updateAnimation()
        }

        private func updateLoadingChrome() {
            let unavailable = item.state == .unavailable
            let showError = unavailable || failed && installedImage == nil
            errorLabel.isHidden = !showError
            retryButton.isHidden = unavailable || !showError
            imageCanvas.isHidden = installedImage == nil
            if visible && installedImage == nil && !failed && loading {
                spinner.startAnimating()
            } else {
                spinner.stopAnimating()
            }
        }

        private func updateAnimation() {
            guard let image = installedImage, animationsAllowed,
                (image.kf.frameSource?.frameCount ?? image.kf.imageFrameCount ?? 1) > 1
            else {
                animatedImage?.stopAnimating()
                animatedImage?.image = nil
                animatedImage?.isHidden = true
                stillImage.stopAnimating()
                stillImage.animationImages = nil
                stillImage.isHidden = false
                return
            }
            guard image.kf.frameSource != nil else {
                if let frames = image.images, !stillImage.isAnimating {
                    stillImage.animationImages = frames
                    stillImage.animationDuration = image.duration
                    stillImage.startAnimating()
                }
                return
            }
            let animated: AnimatedImageView
            if let animatedImage {
                animated = animatedImage
            } else {
                animated = AnimatedImageView(frame: imageCanvas.bounds)
                animated.autoPlayAnimatedImage = false
                animated.needsPrescaling = false
                animated.contentMode = .scaleToFill
                imageCanvas.addSubview(animated)
                animatedImage = animated
            }
            if animated.image !== image { animated.image = image }
            animated.frame = imageCanvas.bounds
            animated.isHidden = false
            stillImage.isHidden = true
            animated.startAnimating()
        }

        private func layoutImageAtFit() {
            guard bounds.width > 0, bounds.height > 0 else { return }
            layingOutImage = true
            zoomAnimationRunning = false
            scrollView.setZoomScale(1, animated: false)
            scrollView.contentInset = .zero
            let imageSize = installedImage?.size ?? item.pixelSize ?? bounds.size
            let scale = min(
                bounds.width / max(1, imageSize.width), bounds.height / max(1, imageSize.height))
            let fitted = CGSize(
                width: max(1, imageSize.width * scale), height: max(1, imageSize.height * scale))
            imageCanvas.frame = CGRect(origin: .zero, size: fitted)
            stillImage.frame = imageCanvas.bounds
            animatedImage?.frame = imageCanvas.bounds
            scrollView.contentSize = fitted
            scrollView.contentOffset = .zero
            centerImage()
            layingOutImage = false
            onZoomChanged?()
        }

        private func centerImage() {
            let insetX = max(0, (scrollView.bounds.width - scrollView.contentSize.width) / 2)
            let insetY = max(0, (scrollView.bounds.height - scrollView.contentSize.height) / 2)
            imageCanvas.center = CGPoint(
                x: scrollView.contentSize.width / 2 + insetX,
                y: scrollView.contentSize.height / 2 + insetY)
            scrollView.bounces = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
        }

        @objc private func retry() {
            guard item.state == .available, mayInteract?() == true, !loading else { return }
            requested = true
            userInitiated = true
            loader.load(item, mediaContext: mediaContext, userInitiated: true)
        }

        @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard mayInteract?() == true, installedImage != nil, !zoomAnimationRunning else {
                return
            }
            let zoomIn = scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
            zoomAnimationRunning = !UIAccessibility.isReduceMotionEnabled
            onZoomChanged?()
            if zoomIn {
                let targetScale = min(3, scrollView.maximumZoomScale)
                let point = gesture.location(in: imageCanvas)
                let width = scrollView.bounds.width / targetScale
                let height = scrollView.bounds.height / targetScale
                let rect = CGRect(
                    x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
                scrollView.zoom(to: rect, animated: zoomAnimationRunning)
            } else {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: zoomAnimationRunning)
            }
            if !zoomAnimationRunning { onZoomChanged?() }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            installedImage == nil ? nil : imageCanvas
        }

        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            if !layingOutImage { onZoomChanged?() }
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard !layingOutImage else { return }
            centerImage()
            onZoomChanged?()
        }

        func scrollViewDidEndZooming(
            _ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat
        ) {
            zoomAnimationRunning = false
            guard !layingOutImage else { return }
            centerImage()
            onZoomChanged?()
        }
    }
#endif
