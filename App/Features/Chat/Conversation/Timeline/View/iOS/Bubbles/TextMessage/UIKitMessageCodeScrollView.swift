#if os(iOS)
    import UIKit

    /// The fixed native header shares the measured TextKit attachment with the
    /// selectable horizontal viewport. SwiftUI cannot embed its controls into this
    /// native selection graph without introducing a second sizing/reuse owner.
    final class MessageCodeScrollView: UIView {
        private let scrollView = UIScrollView()
        private let codeView: UITextView
        private let header = UIView()
        private let languageLabel = UILabel()
        let copyButton = UIButton(type: .system)
        let wrapButton = UIButton(type: .system)
        var toggleWrapping: (() -> Void)?
        private let container: MessageCodeTextContainer
        private var installedHeight: CGFloat = 0
        private let copyController = MessageCodeCopyController()
        private var attachment: MessageCodeAttachment?

        init() {
            let storage = NSTextStorage()
            let manager = NSLayoutManager()
            let container = MessageCodeTextContainer(size: .zero)
            self.container = container
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            storage.addLayoutManager(manager)
            codeView = UITextView(frame: .zero, textContainer: container)
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            super.init(frame: .zero)
            layer.cornerRadius = 8
            clipsToBounds = true
            scrollView.alwaysBounceVertical = false
            scrollView.alwaysBounceHorizontal = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.showsHorizontalScrollIndicator = true
            scrollView.isDirectionalLockEnabled = true
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.delaysContentTouches = false
            codeView.isEditable = false
            codeView.isSelectable = true
            codeView.isScrollEnabled = false
            codeView.backgroundColor = .clear
            codeView.textContainerInset = .zero
            codeView.dataDetectorTypes = []
            codeView.accessibilityLabel = AppLanguage.localized("Code")
            languageLabel.lineBreakMode = .byTruncatingTail
            copyButton.setPreferredSymbolConfiguration(
                UIImage.SymbolConfiguration(pointSize: 14, weight: .regular), forImageIn: .normal)
            copyButton.addTarget(self, action: #selector(copyCode), for: .touchUpInside)
            wrapButton.setPreferredSymbolConfiguration(
                UIImage.SymbolConfiguration(pointSize: 14, weight: .regular), forImageIn: .normal)
            wrapButton.addTarget(self, action: #selector(toggleWrap), for: .touchUpInside)
            header.addSubview(wrapButton)
            addSubview(scrollView)
            scrollView.addSubview(codeView)
            addSubview(header)
            header.addSubview(languageLabel)
            header.addSubview(copyButton)
            copyController.onChange = { [weak self] in self?.updateCopyFeedback() }
            updateCopyFeedback()
        }

        required init?(coder: NSCoder) { nil }

        func apply(
            _ attachment: MessageCodeAttachment, allowsSelection: Bool, copyEnabled: Bool = true,
            visibleHeight: CGFloat? = nil
        ) {
            backgroundColor = attachment.backgroundColor
            header.backgroundColor = attachment.headerBackground
            languageLabel.font = attachment.headerFont
            languageLabel.textColor = attachment.headerForeground
            copyButton.tintColor = attachment.headerForeground
            wrapButton.tintColor = attachment.headerForeground
            wrapButton.setImage(UIImage(systemName: attachment.wrapSymbol), for: .normal)
            wrapButton.accessibilityLabel = attachment.wrapLabel
            wrapButton.toolTip = attachment.wrapLabel
            wrapButton.isEnabled = copyEnabled && toggleWrapping != nil
            scrollView.isScrollEnabled = !attachment.wraps
            codeView.isSelectable = allowsSelection
            copyController.isEnabled = copyEnabled
            copyButton.isEnabled = copyEnabled
            let height = visibleHeight ?? attachment.codeSize.height
            if self.attachment !== attachment || container.wrapping !== attachment.wrapping
                || installedHeight != height
            {
                let sameSource = self.attachment?.code == attachment.code
                let selection =
                    sameSource ? codeView.selectedRange : NSRange(location: 0, length: 0)
                attachment.install(in: container, visibleHeight: height)
                installedHeight = height
                let start = min(selection.location, codeView.textStorage.length)
                codeView.selectedRange = NSRange(
                    location: start,
                    length: min(selection.length, codeView.textStorage.length - start))
                if !sameSource { copyController.reset() }
                languageLabel.text = attachment.language ?? ""
                self.attachment = attachment
                if !sameSource || attachment.wraps {
                    scrollView.setContentOffset(.zero, animated: false)
                }
            }
            codeView.frame = CGRect(
                x: MessageCodeAttachment.horizontalPadding,
                y: MessageCodeAttachment.verticalPadding,
                width: attachment.containerWidth,
                height: max(1, height - MessageCodeAttachment.verticalPadding * 2))
            scrollView.contentSize = CGSize(width: attachment.codeSize.width, height: height)
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let attachment else { return }
            let height = attachment.headerHeight
            header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
            let buttonWidth = min(height, max(0, bounds.width - 2) / 2)
            copyButton.frame = CGRect(
                x: max(0, bounds.width - buttonWidth - 2), y: 0,
                width: buttonWidth, height: height)
            wrapButton.frame = copyButton.frame.offsetBy(dx: -buttonWidth, dy: 0)
            languageLabel.frame = CGRect(
                x: 6, y: 0, width: max(0, wrapButton.frame.minX - 8 - 6), height: height)
            scrollView.frame = CGRect(
                x: 0, y: height, width: bounds.width, height: max(0, bounds.height - height))
        }

        @objc private func toggleWrap() {
            if wrapButton.isEnabled { toggleWrapping?() }
        }

        @objc private func copyCode() {
            guard let attachment else { return }
            copyController.copy(attachment.code)
        }

        private func updateCopyFeedback() {
            copyButton.setImage(UIImage(systemName: copyController.status.symbol), for: .normal)
            copyButton.accessibilityLabel = copyController.status.label
            copyButton.toolTip = copyController.status.label
        }
    }
#endif
