import ChahuaAPI
import SwiftUI

extension View {
    func messageLengthConfirmation(
        _ prompt: Binding<MessageTextPolicy.Prompt?>, editing: Bool = false,
        submit: @escaping (MessageTextPolicy.Prompt, String?) -> Void
    ) -> some View {
        alert(
            prompt.wrappedValue?.oversized == true
                ? LocalizedStringKey("Message text exceeds the 64 KiB limit.")
                : LocalizedStringKey("This message is longer than 12 KiB."),
            isPresented: Binding(
                get: { prompt.wrappedValue != nil },
                set: { if !$0 { prompt.wrappedValue = nil } }),
            presenting: prompt.wrappedValue
        ) { value in
            Button("Back to editing", role: .cancel) {}
            if !value.oversized {
                Button(editing ? LocalizedStringKey("Save anyway") : "Send anyway") {
                    submit(value, nil)
                }
            }
            if let name = value.fileName {
                Button("Send as a text file") { submit(value, name) }
            }
        } message: { value in
            if let name = value.fileName {
                Text("Text file: \(name)")
            } else if value.oversized {
                Text("Shorten the text to continue.")
            }
        }
    }
}
