import SwiftUI

struct GlobalSearchTokenField: View {
    @Binding var query: String
    @Binding var isFocused: Bool
    @Binding var filters: GlobalSearchFilters
    @Binding var selectedToken: GlobalSearchFilter.Kind?
    let selection: GlobalSearchQuerySelection
    let onSubmit: () -> Void
    let onEditSuggestion: (GlobalSearchFilterDraft.Kind) -> Void
    let onSuggestionCommand: (GlobalSearchQueryInput.Command) -> Bool

    @State private var width: CGFloat = 0
    @State private var editingToken: GlobalSearchFilter.Kind?
    @State private var datePickerFocus = GlobalSearchDatePickerFocus()

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(filters.tokens) { token in
                        tokenButton(token)
                    }
                    editor.id(FieldEnd.query)
                }
                .frame(minWidth: width, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .modifier(KeepSearchFieldEndVisible())
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
            .onChange(of: selectedToken) { _, selection in
                if let selection { scroll.scrollTo(selection) }
            }
            .onChange(of: filters.tokens.map(\.id)) { _, ids in
                if let selectedToken, !ids.contains(selectedToken) { self.selectedToken = nil }
                if selectedToken == nil { scroll.scrollTo(FieldEnd.query, anchor: .trailing) }
            }
            .onChange(of: query) {
                scroll.scrollTo(FieldEnd.query, anchor: .trailing)
            }
        }
    }

    private enum FieldEnd { case query }

    private var editor: some View {
        Text(query)
            .font(.body)
            .fixedSize()
            .padding(.trailing, 6)
            .frame(minWidth: 22)
            .frame(maxWidth: max(width, 22), alignment: .leading)
            .hidden()
            .frame(width: filters.tokens.isEmpty ? max(width, 22) : nil)
            .frame(minHeight: 28)
            .overlay {
                GlobalSearchQueryInput(
                    text: $query, isFocused: $isFocused, selection: selection,
                    hidesPrompt: !filters.tokens.isEmpty,
                    hidesCaret: selectedToken != nil, onSubmit: onSubmit,
                    onActivity: { selectedToken = nil }, onCommand: handle)
            }
    }

    private func tokenButton(_ token: GlobalSearchFilter) -> some View {
        let selected = selectedToken == token.kind
        return Button {
            if selected {
                if case .suggestion(let suggestion) = token {
                    onEditSuggestion(suggestion.draftKind)
                } else {
                    if token.kind == .date { datePickerFocus.suspend($isFocused) }
                    editingToken = token.kind
                }
            } else {
                selectedToken = token.kind
                isFocused = true
            }
        } label: {
            HStack(spacing: 4) {
                switch token {
                case .suggestion(let suggestion):
                    let kind = suggestion.draftKind
                    tokenIcon(kind.icon)
                    Text(kind.tokenTitle)
                    Text(suggestion.name).fontWeight(.semibold)
                case .attachment(let option):
                    tokenIcon(option.icon)
                    Text("search-token.has")
                    Text(option.title).fontWeight(.semibold).textCase(.lowercase)
                case .date(let dates):
                    tokenIcon("calendar")
                    dates.filterTitle()?.fontWeight(.semibold)
                }
            }
            .font(.subheadline)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .foregroundStyle(selected ? Color.white : Color.accentColor)
            .background(
                selected ? Color.accentColor : Color.accentColor.opacity(0.14),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint(selected ? Text("Delete again to remove.") : Text(verbatim: ""))
        .accessibilityAction(named: Text("Remove filter")) { remove(token.kind) }
        .accessibilityIdentifier("global-search-token-\(token.kind.rawValue)")
        .popover(
            isPresented: Binding(
                get: { editingToken == token.kind },
                set: { if !$0 { editingToken = nil } }),
            arrowEdge: .top
        ) {
            switch token {
            case .suggestion:
                EmptyView()
            case .attachment:
                attachmentOptions
            case .date:
                GlobalSearchDateFilterPresentation(dates: $filters.dates) { editingToken = nil }
                    .onDisappear { datePickerFocus.restore($isFocused) }
            }
        }
    }

    private func tokenIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .imageScale(.small)
            .accessibilityHidden(true)
    }

    private var attachmentOptions: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(GlobalSearchFilter.Attachment.allCases, id: \.self) { option in
                attachmentOption(option.title, icon: option.icon, value: option)
            }
            Divider()
            attachmentOption("No filter", icon: "xmark", value: nil)
        }
        .padding(8)
        .frame(minWidth: 180)
        .presentationCompactAdaptation(.popover)
    }

    private func attachmentOption(
        _ title: LocalizedStringKey, icon: String, value: GlobalSearchFilter.Attachment?
    ) -> some View {
        let selected = filters.attachment == value
        return Button {
            filters.attachment = value
            editingToken = nil
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer(minLength: 12)
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func remove(_ kind: GlobalSearchFilter.Kind) {
        filters.remove(kind)
        selectedToken = nil
    }

    private func handle(_ command: GlobalSearchQueryInput.Command, atStart: Bool) -> Bool {
        if onSuggestionCommand(command) { return true }
        switch command {
        case .backspace:
            if let selectedToken {
                remove(selectedToken)
            } else if atStart, let last = filters.tokens.last {
                selectedToken = last.kind
            } else {
                return false
            }
        case .deleteForward:
            guard let selectedToken else { return false }
            remove(selectedToken)
        case .left:
            if let selectedToken,
                let index = filters.tokens.firstIndex(where: { $0.kind == selectedToken })
            {
                if index > 0 { self.selectedToken = filters.tokens[index - 1].kind }
            } else if atStart, let last = filters.tokens.last {
                selectedToken = last.kind
            } else {
                return false
            }
        case .right:
            guard let selectedToken,
                let index = filters.tokens.firstIndex(where: { $0.kind == selectedToken })
            else { return false }
            self.selectedToken =
                index + 1 < filters.tokens.count ? filters.tokens[index + 1].kind : nil
        case .up, .down, .tab:
            return false
        case .escape:
            guard selectedToken != nil else { return false }
            selectedToken = nil
        }
        return true
    }
}

private struct KeepSearchFieldEndVisible: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) {
            content
                .defaultScrollAnchor(.trailing, for: .initialOffset)
                .defaultScrollAnchor(.trailing, for: .sizeChanges)
        } else {
            content
        }
    }
}
