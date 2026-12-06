#if os(macOS)
    import AppKit
    import SwiftUI

    struct GlobalSearchQueryInputAppKit: NSViewRepresentable {
        let input: GlobalSearchQueryInput

        func makeCoordinator() -> Coordinator { Coordinator(input) }

        func makeNSView(context: Context) -> Field {
            let field = Field()
            field.delegate = context.coordinator
            field.font = .systemFont(ofSize: NSFont.systemFontSize)
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.lineBreakMode = .byClipping
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.setAccessibilityIdentifier("sidebar-search")
            field.setAccessibilityLabel(input.prompt)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return field
        }

        func updateNSView(_ field: Field, context: Context) {
            let coordinator = context.coordinator
            coordinator.input = input
            field.onClick = input.onActivity
            field.placeholderString = input.hidesPrompt ? nil : input.prompt
            field.setAccessibilityLabel(input.prompt)
            let editor = field.currentEditor() as? NSTextView
            if editor?.hasMarkedText() != true, field.stringValue != input.text {
                field.stringValue = input.text
            }
            editor?.insertionPointColor = input.hidesCaret ? .clear : .controlAccentColor
            coordinator.applySelection(to: editor, request: input.selection.request)
            if (editor != nil) != input.isFocused {
                Task { @MainActor [weak field, weak coordinator] in
                    guard let field, let coordinator, let window = field.window else { return }
                    if coordinator.input.isFocused, field.currentEditor() == nil {
                        window.makeFirstResponder(field)
                        coordinator.applySelection(
                            to: field.currentEditor() as? NSTextView,
                            request: coordinator.input.selection.request)
                    } else if !coordinator.input.isFocused, field.currentEditor() != nil {
                        window.makeFirstResponder(nil)
                    }
                }
            }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize?
        {
            guard let width = proposal.width else { return nil }
            return CGSize(width: width, height: nsView.intrinsicContentSize.height)
        }

        final class Field: NSTextField {
            var onClick: (() -> Void)?

            override func mouseDown(with event: NSEvent) {
                onClick?()
                super.mouseDown(with: event)
            }
        }

        final class Coordinator: NSObject, NSTextFieldDelegate {
            var input: GlobalSearchQueryInput
            private var appliedRequest: UUID?

            func applySelection(
                to editor: NSTextView?, request: GlobalSearchQuerySelection.Request?
            ) {
                guard let editor, let request, request.id != appliedRequest,
                    !editor.hasMarkedText(), request.offset <= editor.string.utf16.count
                else { return }
                appliedRequest = request.id
                editor.setSelectedRange(NSRange(location: request.offset, length: 0))
            }

            @objc private func selectionChanged(_ notification: Notification) {
                guard let editor = notification.object as? NSTextView, !editor.hasMarkedText()
                else { return }
                let range = editor.selectedRange()
                if input.selection.range != range { input.selection.range = range }
            }

            init(_ input: GlobalSearchQueryInput) { self.input = input }

            func controlTextDidBeginEditing(_ notification: Notification) {
                input.isFocused = true
                if let field = notification.object as? NSTextField,
                    let editor = field.currentEditor()
                {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(selectionChanged),
                        name: NSTextView.didChangeSelectionNotification, object: editor)
                }
            }

            func controlTextDidEndEditing(_ notification: Notification) {
                NotificationCenter.default.removeObserver(
                    self, name: NSTextView.didChangeSelectionNotification, object: nil)
                if let editor = notification.userInfo?["NSFieldEditor"] as? NSTextView {
                    editor.insertionPointColor = .textColor
                }
                input.isFocused = false
            }

            func controlTextDidChange(_ notification: Notification) {
                input.onActivity()
                guard let field = notification.object as? NSTextField,
                    (field.currentEditor() as? NSTextView)?.hasMarkedText() != true
                else { return }
                input.text = field.stringValue
            }

            func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector)
                -> Bool
            {
                guard !textView.hasMarkedText() else { return false }
                let command: GlobalSearchQueryInput.Command
                switch selector {
                case #selector(NSResponder.insertNewline(_:)):
                    input.onActivity()
                    input.onSubmit()
                    return true
                case #selector(NSResponder.deleteBackward(_:)): command = .backspace
                case #selector(NSResponder.deleteForward(_:)): command = .deleteForward
                case #selector(NSResponder.moveLeft(_:)): command = .left
                case #selector(NSResponder.moveRight(_:)): command = .right
                case #selector(NSResponder.moveUp(_:)): command = .up
                case #selector(NSResponder.moveDown(_:)): command = .down
                case #selector(NSResponder.insertTab(_:)): command = .tab
                case #selector(NSResponder.cancelOperation(_:)): command = .escape
                default: return false
                }
                return input.onCommand(
                    command, textView.selectedRange() == NSRange(location: 0, length: 0))
            }
        }
    }
#endif
