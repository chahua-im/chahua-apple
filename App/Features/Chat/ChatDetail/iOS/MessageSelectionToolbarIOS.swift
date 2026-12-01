#if os(iOS)
    import SwiftUI

    struct MessageSelectionToolbarIOS: View {
        let count: Int
        let canDelete: Bool
        let canForward: Bool
        let isDeleting: Bool
        let onDelete: () -> Void
        let onLongScreenshot: () -> Void
        let onForward: () -> Void
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = 44

        var body: some View {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 8) {
                        selectionCount
                        controls
                    }
                } else {
                    ZStack {
                        selectionCount
                            .padding(.horizontal, diameter * 2 + 8)
                            .allowsHitTesting(false)
                        controls
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(8)
            .modifier(ChatGlassSurface(shape: Capsule(style: .circular), isInteractive: true))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }

        private var selectionCount: some View {
            HStack(spacing: 8) {
                if isDeleting { ProgressView().controlSize(.small) }
                Text("\(count) selected")
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(minHeight: diameter)
            .accessibilityIdentifier("message-selection-count")
        }

        private var controls: some View {
            HStack(spacing: 8) {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .font(.title3)
                        .frame(width: diameter, height: diameter)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Delete selected messages")
                .foregroundStyle(canDelete ? ChahuaTheme.destructive : Color.secondary)
                .disabled(!canDelete)
                Spacer(minLength: 0)
                Menu {
                    Button("Long Screenshot", systemImage: "doc.text", action: onLongScreenshot)
                        .accessibilityIdentifier("long-screenshot-action")
                        .disabled(!canForward)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3.weight(.semibold))
                        .frame(width: diameter, height: diameter)
                        .contentShape(Circle())
                }
                .accessibilityLabel("More actions")
                .accessibilityIdentifier("message-selection-more")
                .foregroundStyle(Color.primary)
                Button(action: onForward) {
                    Image(systemName: "arrow.turn.up.right")
                        .font(.title3.weight(.semibold))
                        .frame(width: diameter, height: diameter)
                        .foregroundStyle(canForward ? Color.white : Color.secondary)
                        .background(
                            canForward ? ChahuaTheme.accent : Color.secondary.opacity(0.18),
                            in: Circle()
                        )
                        .clipShape(Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel("Forward")
                .disabled(!canForward)
            }
        }
    }
#endif
