import SwiftUI

struct GlobalSearchView: View {
    @ObservedObject var model: GlobalSearchModel
    let focusRequest: Int
    let onClose: () -> Void
    let isArchived: Bool
    @State private var isQueryFocused = false
    @State private var filters = GlobalSearchFilters()
    @State private var selectedToken: GlobalSearchFilter.Kind?
    @State private var showsSampleNotice = false
    @State private var selection = GlobalSearchQuerySelection()
    @State private var dismissedQuery: String?
    @State private var suggestionIndex = 0

    private var activeDraft: GlobalSearchFilterDraft? {
        guard isQueryFocused, dismissedQuery != model.query else { return nil }
        return GlobalSearchFilterDraft(query: model.query, selection: selection.range)
    }

    var body: some View {
        let draft = activeDraft
        VStack(spacing: 0) {
            GlobalSearchHeader(
                query: $model.query, isFocused: $isQueryFocused, filters: $filters,
                selectedToken: $selectedToken, selection: selection,
                onEditSuggestion: startAutocomplete,
                onSuggestionCommand: suggestionCommand, onSubmit: submit, onClear: clear,
                onClose: onClose, isArchived: isArchived)
            GlobalSearchFilterRow(
                attachment: $filters.attachment, dates: $filters.dates,
                isQueryFocused: $isQueryFocused,
                isSuggestionActive: { kind in
                    draft?.kind == kind || filters.tokens.contains { $0.kind == kind.tokenKind }
                },
                onChooseSuggestion: startAutocomplete
            )
            .padding(.bottom, 4)
            ScrollView {
                if let draft {
                    GlobalSearchSuggestions(
                        draft: draft,
                        suggestions: model.suggestions(for: draft.kind, matching: draft.name),
                        selectedIndex: highlightedSuggestion, onChoose: commitSuggestion
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Sample data")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if model.trimmedQuery.isEmpty {
                            GlobalSearchEmptyView(
                                recents: model.recentQueries, onUseRecent: model.useRecent,
                                onRemoveRecent: model.removeRecent,
                                onClearRecents: model.clearRecents,
                                onSampleAction: showSampleNotice)
                        } else {
                            GlobalSearchResultsView(
                                snapshot: model.results, query: model.trimmedQuery,
                                category: model.category,
                                sort: $model.sort, onSelectCategory: select,
                                onActivate: showSampleNotice)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }
            .id(model.category)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            GlobalSearchTypeBar(selection: $model.category)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .onChange(of: focusRequest, initial: true) { _, _ in isQueryFocused = true }
        .onChange(of: model.query) { _, _ in
            suggestionIndex = 0
            dismissedQuery = nil
        }
        .onChange(of: draft?.kind) { _, _ in suggestionIndex = 0 }
        .onChange(of: draft?.name) { _, _ in suggestionIndex = 0 }
        #if os(macOS)
            .onExitCommand {
                if suggestionCommand(.escape) {
                    return
                } else if selectedToken != nil {
                    selectedToken = nil
                } else if !showsSampleNotice {
                    onClose()
                }
            }
        #endif
        .alert("Sample data", isPresented: $showsSampleNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(
                "This search uses sample data. No chat will open and no account changes will be made."
            )
        }
    }

    private func select(_ category: GlobalSearchCategory) {
        model.category = category
    }

    private func clear() {
        filters = GlobalSearchFilters()
        selectedToken = nil
        selection.move(to: 0)
        dismissedQuery = nil
        model.clearQuery()
        isQueryFocused = true
    }

    private func submit() {
        if let draft = activeDraft {
            chooseHighlightedSuggestion(in: draft)
            return
        }
        model.submitQuery()
        #if os(iOS)
            isQueryFocused = false
        #endif
    }

    private var highlightedSuggestion: Int? {
        #if os(macOS)
            suggestionIndex
        #else
            nil
        #endif
    }

    private func startAutocomplete(_ kind: GlobalSearchFilterDraft.Kind) {
        let query = model.query
        let caret = isQueryFocused ? selection.range : nil
        let draft = GlobalSearchFilterDraft(query: query, selection: caret)
        if draft?.kind != kind {
            let replacement = draft.map { NSRange($0.range, in: query) } ?? caret
            let (text, offset) = GlobalSearchFilterDraft.inserting(
                kind, in: query, selection: replacement)
            model.query = text
            selection.move(to: offset)
        }
        dismissedQuery = nil
        selectedToken = nil
        suggestionIndex = 0
        isQueryFocused = true
    }

    private func commitSuggestion(_ suggestion: GlobalSearchSuggestion) {
        guard let draft = activeDraft, draft.kind == suggestion.draftKind else { return }
        let (text, offset) = draft.committing(in: model.query)
        filters.setSuggestion(suggestion)
        model.query = text
        selection.move(to: offset)
        isQueryFocused = true
    }

    @discardableResult
    private func chooseHighlightedSuggestion(in draft: GlobalSearchFilterDraft) -> Bool {
        let options = model.suggestions(for: draft.kind, matching: draft.name)
        guard options.indices.contains(suggestionIndex) else { return false }
        commitSuggestion(options[suggestionIndex])
        return true
    }

    private func suggestionCommand(_ command: GlobalSearchQueryInput.Command) -> Bool {
        guard let draft = activeDraft else { return false }
        switch command {
        case .escape:
            dismissedQuery = model.query
        case .up, .down:
            let count = model.suggestions(for: draft.kind, matching: draft.name).count
            guard count > 0 else { return false }
            suggestionIndex =
                switch command {
                case .up: max(0, suggestionIndex - 1)
                default: min(count - 1, suggestionIndex + 1)
                }
        case .tab:
            return chooseHighlightedSuggestion(in: draft)
        default: return false
        }
        return true
    }

    private func showSampleNotice() {
        model.submitQuery()
        showsSampleNotice = true
    }
}
