import SwiftUI

struct GlobalSearchHeader: View {
    @Binding var query: String
    let isFocused: FocusState<Bool>.Binding
    let onSubmit: () -> Void
    let onClear: () -> Void
    let onClose: () -> Void
    let isArchived: Bool

    var body: some View {
        ConversationListHeaderLayout(isArchived: isArchived, showsArchiveTitle: false) {
            field
        } actions: {
            closeButton
        }
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.primary.opacity(0.60))
                .accessibilityHidden(true)
            // Let the native text field own its placeholder, marked text and Return key.
            TextField("Search chats, people and messages", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
                .submitLabel(.search)
                .focused(isFocused)
                .accessibilityIdentifier("sidebar-search")
                .onSubmit(onSubmit)
            if !query.isEmpty {
                Button(action: onClear) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.primary.opacity(0.60))
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("global-search-clear")
                .help("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: CircularHeaderIcon.diameter)
        .modifier(ChatGlassSurface(shape: Capsule(style: .circular)))
    }

    private var closeButton: some View {
        CircularHeaderButton(systemImage: "xmark", action: onClose)
            .accessibilityLabel("Close search")
            .accessibilityIdentifier("global-search-close")
            .help("Close search")
    }
}
