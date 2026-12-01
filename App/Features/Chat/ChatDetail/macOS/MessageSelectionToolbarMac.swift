#if os(macOS)
    import SwiftUI

    struct MessageSelectionToolbarMac: View {
        let count: Int
        let canDelete: Bool
        let canForward: Bool
        let isDeleting: Bool
        let onDelete: () -> Void
        let onCancel: () -> Void
        let onForward: () -> Void

        var body: some View {
            HStack(spacing: 16) {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("Delete selected messages")
                .foregroundStyle(canDelete ? ChahuaTheme.destructive : Color.secondary)
                .disabled(!canDelete)
                Spacer(minLength: 0)
                if isDeleting { ProgressView().controlSize(.small) }
                Text("\(count) messages").font(.headline)
                Spacer(minLength: 0)
                Button("Cancel", action: onCancel)
                    .foregroundStyle(ChahuaTheme.accent)
                    .keyboardShortcut(.cancelAction)
                Button(action: onForward) {
                    Image(systemName: "arrowshape.turn.up.right")
                }
                .accessibilityLabel("Forward")
                .foregroundStyle(canForward ? ChahuaTheme.accent : Color.secondary)
                .disabled(!canForward)
            }
            .buttonStyle(.plain)
            .padding()
            .modifier(ChatGlassSurface(shape: Capsule(style: .circular), isInteractive: true))
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
    }
#endif
