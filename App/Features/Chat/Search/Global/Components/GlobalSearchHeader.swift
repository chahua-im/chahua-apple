import SwiftUI

struct GlobalSearchHeader: View {
    @Binding var query: String
    @Binding var isFocused: Bool
    @Binding var filters: GlobalSearchFilters
    @Binding var selectedToken: GlobalSearchFilter.Kind?
    let selection: GlobalSearchQuerySelection
    let onEditSuggestion: (GlobalSearchFilterDraft.Kind) -> Void
    let onSuggestionCommand: (GlobalSearchQueryInput.Command) -> Bool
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
            GlobalSearchTokenField(
                query: $query, isFocused: $isFocused, filters: $filters,
                selectedToken: $selectedToken, selection: selection, onSubmit: onSubmit,
                onEditSuggestion: onEditSuggestion, onSuggestionCommand: onSuggestionCommand)
            if !query.isEmpty || !filters.tokens.isEmpty {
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
