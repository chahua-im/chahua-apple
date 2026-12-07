import SwiftUI

struct GlobalSearchView: View {
    @ObservedObject var model: GlobalSearchModel
    let focusRequest: Int
    let onClose: () -> Void
    let isArchived: Bool
    let onActivate: (GlobalSearchDestination) -> Void
    @Environment(\.calendar) private var calendar
    @State private var isQueryFocused = false
    @State private var filters = GlobalSearchFilters()
    @State private var selectedToken: GlobalSearchFilter.Kind?
    @State private var retry = 0
    @State private var suggestionRetry = 0
    @State private var pageRequest = 0
    @State private var selection = GlobalSearchQuerySelection()
    @State private var dismissedQuery: String?
    @State private var suggestionIndex = 0

    private struct SearchTaskID: Equatable {
        let request: GlobalSearchRequest?
        let retry: Int
    }

    private struct SuggestionTaskID: Equatable {
        let kind: GlobalSearchFilterDraft.Kind
        let name: String
        let retry: Int
    }

    private var request: GlobalSearchRequest {
        GlobalSearchRequest(
            keyword: model.trimmedQuery, category: model.category,
            sort: model.sort, filters: filters, calendar: calendar)
    }

    private var activeDraft: GlobalSearchFilterDraft? {
        guard isQueryFocused, dismissedQuery != model.query else { return nil }
        return GlobalSearchFilterDraft(query: model.query, selection: selection.range)
    }

    var body: some View {
        let draft = activeDraft
        let request = request
        let suggestionsTask = draft.map {
            SuggestionTaskID(kind: $0.kind, name: $0.name, retry: suggestionRetry)
        }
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
                        selectedIndex: highlightedSuggestion, onChoose: commitSuggestion,
                        isLoading: model.suggestionsLoading, failed: model.suggestionsFailed,
                        onRetry: { suggestionRetry += 1 }
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        if request.isEmpty {
                            GlobalSearchEmptyView(
                                recents: model.recentQueries, onUseRecent: model.useRecent,
                                onRemoveRecent: model.removeRecent,
                                onClearRecents: model.clearRecents,
                                onActivate: onActivate)
                        } else if model.loadedRequest != request || model.isLoading {
                            ProgressView("Searching…").frame(maxWidth: .infinity).padding(
                                .vertical, 24)
                        } else {
                            if model.failed {
                                VStack(spacing: 6) {
                                    Text("Search unavailable").foregroundStyle(.secondary)
                                    Button("Retry") { retry += 1 }
                                }
                                .frame(maxWidth: .infinity)
                            }
                            if !model.failed || model.results.count(in: .all) > 0 {
                                GlobalSearchResultsView(
                                    snapshot: model.results, query: model.trimmedQuery,
                                    category: request.category,
                                    sort: $model.sort,
                                    showsSort: request.wantsMessages && !request.keyword.isEmpty,
                                    hasMoreMessages: model.nextOffset != nil,
                                    onSelectCategory: select, onActivate: activate)
                            }
                            if model.nextOffset != nil,
                                request.category == .messages
                                    || (request.category == .all && !model.results.isMixed
                                        && model.results.chats.isEmpty
                                        && model.results.threads.isEmpty
                                        && model.results.people.isEmpty)
                            {
                                if model.isLoadingMore {
                                    ProgressView()
                                } else {
                                    Button(model.pageFailed ? "Retry" : "Load more") {
                                        pageRequest += 1
                                    }
                                }
                            } else if model.nextOffset != nil && model.results.messages.isEmpty {
                                Button("Load more") { model.category = .messages }
                            }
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
            GlobalSearchTypeBar(selection: $model.category, locksToMessages: request.hasFilters)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .task(id: SearchTaskID(request: draft == nil ? request : nil, retry: retry)) {
            if draft == nil { await model.load(request) }
        }
        .task(id: suggestionsTask) {
            if let suggestionsTask {
                await model.loadSuggestions(for: suggestionsTask.kind, name: suggestionsTask.name)
            }
        }
        .task(id: pageRequest) {
            if pageRequest > 0 { await model.loadMore(request) }
        }
        .onChange(of: request) { _, _ in pageRequest = 0 }
        .onChange(of: retry) { _, _ in pageRequest = 0 }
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
                } else {
                    onClose()
                }
            }
        #endif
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

    private func activate(_ destination: GlobalSearchDestination) {
        model.submitQuery()
        onActivate(destination)
    }
}
