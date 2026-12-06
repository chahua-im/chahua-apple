import SwiftUI

struct GlobalSearchEmptyView: View {
    let recents: [String]
    let onUseRecent: (String) -> Void
    let onRemoveRecent: (String) -> Void
    let onClearRecents: () -> Void
    let onSampleAction: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let shortcuts =
                dynamicType.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 18))
            shortcuts {
                shortcut("Create group", systemImage: "person.2")
                shortcut("Join group", systemImage: "link")
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Recent searches")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    if !recents.isEmpty {
                        Button("Clear", action: onClearRecents)
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel("Clear recent searches")
                    }
                }
                ForEach(recents, id: \.self) { query in
                    if query != recents.first { Divider() }
                    HStack(spacing: 8) {
                        Button {
                            onUseRecent(query)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "clock")
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                Text(verbatim: query)
                            }
                            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button {
                            onRemoveRecent(query)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(
                                    minWidth: CircularHeaderIcon.diameter,
                                    minHeight: CircularHeaderIcon.diameter
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove recent search \(query)")
                    }
                }
            }
            Text("Recent searches are kept only for this session.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func shortcut(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Button(action: onSampleAction) {
            VStack(spacing: 6) {
                CircularHeaderIcon(systemImage: systemImage)
                    .foregroundStyle(Color.accentColor)
                    .background(Color.accentColor.opacity(0.12), in: Circle())
                    .accessibilityHidden(true)
                Text(title).font(.subheadline.weight(.semibold))
            }
        }
        .buttonStyle(.plain)
    }
}
