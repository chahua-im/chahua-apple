import SwiftUI

struct GlobalSearchView: View {
    @ObservedObject var model: GlobalSearchModel
    let focusRequest: Int
    let onClose: () -> Void
    let isArchived: Bool
    @FocusState private var isQueryFocused: Bool
    @State private var showsSampleNotice = false

    var body: some View {
        VStack(spacing: 0) {
            GlobalSearchHeader(
                query: $model.query, isFocused: $isQueryFocused, onSubmit: submit,
                onClear: clear, onClose: onClose, isArchived: isArchived)
            GlobalSearchFilterRow()
                .padding(.bottom, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Sample data")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if model.trimmedQuery.isEmpty {
                        GlobalSearchEmptyView(
                            recents: model.recentQueries, onUseRecent: model.useRecent,
                            onRemoveRecent: model.removeRecent, onClearRecents: model.clearRecents,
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
            .id(model.category)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            GlobalSearchTypeBar(selection: $model.category)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .onChange(of: focusRequest, initial: true) { _, _ in isQueryFocused = true }
        #if os(macOS)
            .onExitCommand {
                if !showsSampleNotice { onClose() }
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
        model.clearQuery()
        isQueryFocused = true
    }

    private func submit() {
        model.submitQuery()
        #if os(iOS)
            isQueryFocused = false
        #endif
    }

    private func showSampleNotice() {
        model.submitQuery()
        showsSampleNotice = true
    }
}
