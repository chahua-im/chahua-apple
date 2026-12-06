#if canImport(UIKit)
    import SwiftUI
    import UIKit

    struct GlobalSearchQueryInputUIKit: UIViewRepresentable {
        let input: GlobalSearchQueryInput

        func makeCoordinator() -> Coordinator { Coordinator(input) }

        func makeUIView(context: Context) -> Field {
            let field = Field()
            field.delegate = context.coordinator
            field.font = .preferredFont(forTextStyle: .body)
            field.adjustsFontForContentSizeCategory = true
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.returnKeyType = .search
            field.accessibilityIdentifier = "sidebar-search"
            field.addTarget(
                context.coordinator, action: #selector(Coordinator.textChanged),
                for: .editingChanged)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return field
        }

        func updateUIView(_ field: Field, context: Context) {
            let coordinator = context.coordinator
            coordinator.input = input
            field.onCommand = input.onCommand
            field.placeholder = input.hidesPrompt ? nil : input.prompt
            field.accessibilityLabel = input.prompt
            field.tintColor = input.hidesCaret ? .clear : nil
            if field.markedTextRange == nil, field.text != input.text { field.text = input.text }
            if field.isFirstResponder != input.isFocused {
                Task { @MainActor [weak field, weak coordinator] in
                    guard let field, let coordinator, field.window != nil else { return }
                    if coordinator.input.isFocused, !field.isFirstResponder {
                        field.becomeFirstResponder()
                    } else if !coordinator.input.isFocused, field.isFirstResponder {
                        field.resignFirstResponder()
                    }
                }
            }
        }

        final class Coordinator: NSObject, UITextFieldDelegate {
            var input: GlobalSearchQueryInput

            init(_ input: GlobalSearchQueryInput) { self.input = input }

            @objc func textChanged(_ field: UITextField) {
                input.onActivity()
                if field.markedTextRange == nil { input.text = field.text ?? "" }
            }

            func textFieldDidBeginEditing(_ textField: UITextField) { input.isFocused = true }

            func textFieldDidEndEditing(_ textField: UITextField) { input.isFocused = false }

            func textFieldShouldReturn(_ textField: UITextField) -> Bool {
                guard textField.markedTextRange == nil else { return false }
                input.onActivity()
                input.onSubmit()
                return false
            }

            func textFieldDidChangeSelection(_ textField: UITextField) {
                // A tap in the query restores the caret even when its position is unchanged.
                if (textField as? Field)?.isTracking == true { input.onActivity() }
            }
        }

        final class Field: UITextField {
            var onCommand: (GlobalSearchQueryInput.Command, Bool) -> Bool = { _, _ in false }

            override func deleteBackward() {
                if !handle(.backspace) { super.deleteBackward() }
            }

            override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
                if let press = presses.first, presses.count == 1, let key = press.key,
                    key.modifierFlags.intersection([.shift, .alternate, .control, .command]).isEmpty
                {
                    let command: GlobalSearchQueryInput.Command? =
                        switch key.keyCode {
                        case .keyboardLeftArrow: .left
                        case .keyboardRightArrow: .right
                        case .keyboardEscape: .escape
                        case .keyboardDeleteForward: .deleteForward
                        default: nil
                        }
                    if let command, handle(command) { return }
                }
                super.pressesBegan(presses, with: event)
            }

            private func handle(_ command: GlobalSearchQueryInput.Command) -> Bool {
                guard markedTextRange == nil, let selection = selectedTextRange else {
                    return false
                }
                let atStart =
                    selection.isEmpty
                    && compare(selection.start, to: beginningOfDocument) == .orderedSame
                return onCommand(command, atStart)
            }
        }
    }
#endif
