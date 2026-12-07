import SwiftUI

struct GlobalSearchSuggestions: View {
    let draft: GlobalSearchFilterDraft
    let suggestions: [GlobalSearchSuggestion]
    let selectedIndex: Int?
    let onChoose: (GlobalSearchSuggestion) -> Void
    let isLoading: Bool
    let failed: Bool
    let onRetry: () -> Void

    var body: some View {
        let selectedID = selectedIndex.flatMap {
            suggestions.indices.contains($0) ? suggestions[$0].id : nil
        }
        VStack(alignment: .leading, spacing: 2) {
            heading
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)

            if isLoading && suggestions.isEmpty {
                ProgressView("Searching…").padding(8)
            } else if failed {
                Button("Retry", action: onRetry).padding(8)
            } else if suggestions.isEmpty {
                emptyMessage
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            ForEach(suggestions) { suggestion in
                let selected = selectedID == suggestion.id
                Button {
                    onChoose(suggestion)
                } label: {
                    HStack(spacing: 8) {
                        AvatarView(
                            url: avatarURL(for: suggestion), displayName: suggestion.name,
                            diameter: min(rowHeight - 8, 28)
                        )
                        .accessibilityHidden(true)
                        Text(suggestion.name).fontWeight(.semibold)
                        subtitle(for: suggestion)
                            .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                        Spacer(minLength: 4)
                        if selected {
                            Image(systemName: "return").accessibilityHidden(true)
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(selected ? Color.white : .primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(minHeight: rowHeight)
                    .background(
                        selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(
                    "global-search-\(suggestion.draftKind.tokenKind.rawValue)-\(suggestion.id)")
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ChatGlassSurface(shape: RoundedRectangle(cornerRadius: 16)))
    }

    private var heading: Text {
        switch (draft.kind, draft.name.isEmpty) {
        case (.sender, true): Text("People")
        case (.sender, false): Text("People matching “\(draft.name)”")
        case (.conversation, true): Text("Chats")
        case (.conversation, false): Text("Chats matching “\(draft.name)”")
        }
    }

    private var emptyMessage: Text {
        switch draft.kind {
        case .sender: Text("No matching people")
        case .conversation: Text("No matching chats")
        }
    }

    private func avatarURL(for suggestion: GlobalSearchSuggestion) -> URL? {
        let url =
            switch suggestion {
            case .person(let person): person.avatarURL
            case .chat(let chat): chat.avatarURL
            case .thread(let thread): thread.avatarURL
            }
        return url.flatMap(URL.init(string:))
    }

    private func subtitle(for suggestion: GlobalSearchSuggestion) -> Text {
        switch suggestion {
        case .person(let person):
            if !person.handle.isEmpty {
                Text(verbatim: "@\(person.handle)")
            } else {
                Text(verbatim: "")
            }
        case .chat(let chat):
            switch chat.kind {
            case .group: Text("Group")
            case .directMessage: Text("Direct message")
            }
        case .thread(let thread):
            Text("Thread in \(thread.chat)")
        }
    }

    private var rowHeight: CGFloat {
        #if os(macOS)
            30
        #else
            44
        #endif
    }
}
