#if os(macOS)
    import AppKit

    /// AppKit owns the fixed header and selectable code viewport inside
    /// one measured attachment. A SwiftUI subtree cannot share this TextKit
    /// selection graph or its recycled native layout without remeasurement.
    final class MessageCodeScrollView: NSScrollView {
        private let codeView: NSTextView
        private let languageLabel = NSTextField(labelWithString: "")
        let copyButton = MessageTextActionButton()
        let wrapButton = MessageTextActionButton()
        var toggleWrapping: (() -> Void)?
        private let container: MessageCodeTextContainer
        private var installedHeight: CGFloat = 0
        private let copyController = MessageCodeCopyController()
        private var attachment: MessageCodeAttachment?

        override var isFlipped: Bool { true }

        override func resetCursorRects() {
            super.resetCursorRects()
            guard let attachment else { return }
            addCursorRect(
                CGRect(x: 0, y: 0, width: bounds.width, height: attachment.headerHeight),
                cursor: .arrow)
        }

        init() {
            let storage = NSTextStorage()
            let manager = NSLayoutManager()
            let container = MessageCodeTextContainer(size: .zero)
            self.container = container
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            storage.addLayoutManager(manager)
            codeView = NSTextView(frame: .zero, textContainer: container)
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = 8
            layer?.masksToBounds = true
            drawsBackground = true
            // The scroll view paints the code surface. NSClipView's default
            // opaque backing otherwise covers it (and white sent code disappears).
            contentView.drawsBackground = false
            hasHorizontalScroller = true
            hasVerticalScroller = false
            autohidesScrollers = true
            scrollerStyle = .overlay
            borderType = .noBorder
            codeView.isEditable = false
            codeView.isSelectable = true
            codeView.isRichText = true
            codeView.drawsBackground = false
            codeView.textContainerInset = CGSize(
                width: MessageCodeAttachment.horizontalPadding,
                height: MessageCodeAttachment.verticalPadding)
            codeView.isHorizontallyResizable = false
            codeView.isVerticallyResizable = false
            codeView.setAccessibilityLabel(AppLanguage.localized("Code"))
            languageLabel.lineBreakMode = .byTruncatingTail
            languageLabel.maximumNumberOfLines = 1
            for button in [copyButton, wrapButton] {
                button.isBordered = false
                button.imagePosition = .imageOnly
                button.imageScaling = .scaleProportionallyDown
                button.target = self
            }
            copyButton.action = #selector(copyCode)
            wrapButton.action = #selector(toggleWrap)
            documentView = codeView
            addSubview(languageLabel)
            addSubview(copyButton)
            addSubview(wrapButton)
            copyController.onChange = { [weak self] in self?.updateCopyFeedback() }
            updateCopyFeedback()
        }

        required init?(coder: NSCoder) { nil }

        func apply(
            _ attachment: MessageCodeAttachment, allowsSelection: Bool = true,
            copyEnabled: Bool = true, visibleHeight: CGFloat? = nil
        ) {
            backgroundColor = attachment.backgroundColor
            languageLabel.font = attachment.headerFont
            languageLabel.textColor = attachment.headerForeground
            copyButton.contentTintColor = attachment.headerForeground
            wrapButton.contentTintColor = attachment.headerForeground
            wrapButton.image = NSImage(
                systemSymbolName: attachment.wrapSymbol,
                accessibilityDescription: attachment.wrapLabel)
            wrapButton.setAccessibilityLabel(attachment.wrapLabel)
            wrapButton.toolTip = attachment.wrapLabel
            wrapButton.isEnabled = copyEnabled && toggleWrapping != nil
            hasHorizontalScroller = !attachment.wraps
            if codeView.isSelectable != allowsSelection { codeView.isSelectable = allowsSelection }
            copyController.isEnabled = copyEnabled
            copyButton.isEnabled = copyEnabled
            let height = visibleHeight ?? attachment.codeSize.height
            if self.attachment !== attachment || container.wrapping !== attachment.wrapping
                || installedHeight != height
            {
                let sameSource = self.attachment?.code == attachment.code
                let selection = codeView.selectedRange()
                attachment.install(in: container, visibleHeight: height)
                installedHeight = height
                languageLabel.stringValue = attachment.language ?? ""
                self.attachment = attachment
                window?.invalidateCursorRects(for: self)
                if sameSource {
                    let length = codeView.textStorage?.length ?? 0
                    let start = min(selection.location, length)
                    codeView.setSelectedRange(
                        NSRange(
                            location: start,
                            length: min(selection.length, length - start)))
                } else {
                    resetInteraction()
                }
            }
            let frame = CGRect(x: 0, y: 0, width: attachment.codeSize.width, height: height)
            if codeView.frame != frame { codeView.frame = frame }
            tile()
            if attachment.wraps && contentView.bounds.origin != .zero {
                contentView.scroll(to: .zero)
                reflectScrolledClipView(contentView)
            }
            needsLayout = true
            needsDisplay = true
        }

        override func scrollWheel(with event: NSEvent) {
            // A wrapped block has no scrollable axis of its own. Send gestures
            // over it to the timeline, including when it fills the viewport.
            if attachment?.wraps == true {
                nextResponder?.scrollWheel(with: event)
            } else {
                super.scrollWheel(with: event)
            }
        }

        override func tile() {
            super.tile()
            guard let attachment else { return }
            let height = attachment.headerHeight
            // Keep the original NSScrollView as the wheel/selection owner. Reserve
            // a fixed header by tiling its native clip below non-scrolling controls,
            // rather than nesting another scroll view behind a wrapper.
            var clip = contentView.frame
            clip.origin.y += height
            clip.size.height = max(0, clip.height - height)
            if contentView.frame != clip { contentView.frame = clip }
            let buttonWidth = min(height, max(0, bounds.width - 2) / 2)
            copyButton.frame = CGRect(
                x: max(0, bounds.width - buttonWidth - 2), y: 0,
                width: buttonWidth, height: height)
            wrapButton.frame = copyButton.frame.offsetBy(dx: -buttonWidth, dy: 0)
            let labelHeight = min(height, ceil(languageLabel.intrinsicContentSize.height))
            languageLabel.frame = CGRect(
                x: 6, y: (height - labelHeight) / 2,
                width: max(0, wrapButton.frame.minX - 8 - 6), height: labelHeight)
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            if let attachment {
                attachment.backgroundColor.setFill()
                bounds.fill()
                attachment.headerBackground.setFill()
                CGRect(x: 0, y: 0, width: bounds.width, height: attachment.headerHeight).fill()
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        @objc private func toggleWrap() {
            if wrapButton.isEnabled { toggleWrapping?() }
        }

        @objc private func copyCode() {
            guard let attachment else { return }
            copyController.copy(attachment.code)
        }

        private func updateCopyFeedback() {
            copyButton.image = NSImage(
                systemSymbolName: copyController.status.symbol,
                accessibilityDescription: copyController.status.label
            )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular))
            copyButton.setAccessibilityLabel(copyController.status.label)
            copyButton.toolTip = copyController.status.label
        }

        func resetInteraction() {
            copyController.reset()
            let empty = NSRange(location: 0, length: 0)
            if codeView.selectedRange() != empty { codeView.setSelectedRange(empty) }
            if contentView.bounds.origin != .zero {
                contentView.scroll(to: .zero)
                reflectScrolledClipView(contentView)
            }
        }

        func clear() {
            resetInteraction()
            attachment = nil
            container.wrapping = nil
            toggleWrapping = nil
            wrapButton.isEnabled = false
            copyController.isEnabled = false
            copyButton.isEnabled = false
            languageLabel.stringValue = ""
            codeView.textStorage?.setAttributedString(NSAttributedString(string: ""))
            codeView.frame = .zero
        }
    }

    /// Secondary/control clicks on text controls never become a message context gesture.
    /// The timeline's local event monitor recognizes this target before the row.
    final class MessageTextActionButton: NSButton {
        override func rightMouseDown(with event: NSEvent) {}
        override func menu(for event: NSEvent) -> NSMenu? { nil }
        override func mouseDown(with event: NSEvent) {
            guard !event.modifierFlags.contains(.control) else { return }
            super.mouseDown(with: event)
        }
    }
#endif
