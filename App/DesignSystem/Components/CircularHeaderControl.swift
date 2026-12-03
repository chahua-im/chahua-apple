import SwiftUI

/// The visible glass and the interaction region use the same platform diameter.
struct CircularHeaderIcon: View {
    #if os(macOS)
        nonisolated static let diameter: CGFloat = 37
        private static let glyphSize: CGFloat = 16
    #else
        nonisolated static let diameter: CGFloat = 44
        private static let glyphSize: CGFloat = 20
    #endif

    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: Self.glyphSize, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: Self.diameter, height: Self.diameter)
            .contentShape(Circle())
    }
}

/// For standalone controls, not system toolbar items or labeled capsules.
struct CircularHeaderButton: View {
    let systemImage: String
    var role: ButtonRole? = nil
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(role: role, action: action) {
            CircularHeaderIcon(systemImage: systemImage)
                .modifier(ChatGlassSurface(shape: Circle(), isInteractive: isEnabled))
        }
        .buttonStyle(.plain)
    }
}

struct CircularHeaderMenu<Items: View>: View {
    var systemImage = "ellipsis"
    @ViewBuilder let items: () -> Items
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Menu(content: items) {
            CircularHeaderIcon(systemImage: systemImage)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .tint(.primary)
        // AppKit renders a native menu label; glass inside that label is lost.
        .frame(width: CircularHeaderIcon.diameter, height: CircularHeaderIcon.diameter)
        .modifier(ChatGlassSurface(shape: Circle(), isInteractive: isEnabled))
    }
}
