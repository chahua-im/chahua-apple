import SwiftUI

struct GlobalSearchResultsView: View {
    let snapshot: GlobalSearchSnapshot
    let query: String
    let category: GlobalSearchCategory
    @Binding var sort: GlobalSearchSort
    let onSelectCategory: (GlobalSearchCategory) -> Void
    let onActivate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            let sections = snapshot.sections(for: category)
            if sections.isEmpty {
                if category == .messages { sectionHeader(.messages) }
                Text("No results found")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                ForEach(sections, id: \.self) { section in
                    switch section {
                    case .invite:
                        if let invite = snapshot.invite {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Invite").font(.headline).accessibilityAddTraits(.isHeader)
                                GlobalSearchInviteCard(invite: invite, onActivate: onActivate)
                            }
                        }
                    case .results(let type):
                        VStack(alignment: .leading, spacing: 4) {
                            sectionHeader(type)
                            resultRows(type)
                        }
                    }
                }
            }
        }
    }

    private func sectionHeader(_ type: GlobalSearchCategory) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                sectionTitle(type).fixedSize()
                if type == .messages {
                    Spacer(minLength: 8)
                    sortMenu.fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                sectionTitle(type)
                if type == .messages { sortMenu }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func sectionTitle(_ type: GlobalSearchCategory) -> some View {
        let count = snapshot.count(in: type)
        if category == .all {
            Button {
                onSelectCategory(type)
            } label: {
                HStack(spacing: 6) {
                    Text(type.title).font(.headline)
                    Text(count, format: .number).font(.subheadline).foregroundStyle(.secondary)
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
        } else {
            countLabel(type, count: count)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
        }
    }

    @ViewBuilder
    private func countLabel(_ type: GlobalSearchCategory, count: Int) -> some View {
        switch type {
        case .all: EmptyView()
        case .chats:
            let chats = Text("\(snapshot.chats.count) chats")
            let threads = Text("\(snapshot.threads.count) threads")
            if snapshot.threads.isEmpty {
                chats
            } else if snapshot.chats.isEmpty {
                threads
            } else {
                Text("\(chats) · \(threads)")
            }
        case .people: Text("\(count) people")
        case .messages: Text("\(count) messages")
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Message sort order", selection: $sort) {
                ForEach(GlobalSearchSort.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label {
                Text(sort.title)
            } icon: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color.accentColor)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Message sort order")
        .accessibilityValue(Text(sort.title))
    }

    @ViewBuilder
    private func resultRows(_ type: GlobalSearchCategory) -> some View {
        switch type {
        case .all:
            EmptyView()
        case .chats:
            let (chats, threads) = snapshot.visibleChats(for: category)
            VStack(spacing: 0) {
                rows(chats) { chat in
                    GlobalSearchChatRow(chat: chat, query: query, onActivate: onActivate)
                }
                if !chats.isEmpty && !threads.isEmpty { Divider() }
                rows(threads) { thread in
                    GlobalSearchThreadRow(thread: thread, query: query, onActivate: onActivate)
                }
            }
        case .people:
            rows(snapshot.visiblePeople(for: category)) { person in
                GlobalSearchPersonRow(person: person, query: query, onActivate: onActivate)
            }
        case .messages:
            rows(snapshot.visibleMessages(for: category)) { message in
                GlobalSearchMessageRow(message: message, query: query, onActivate: onActivate)
            }
        }
    }

    private func rows<Item: Identifiable, Row: View>(
        _ items: ArraySlice<Item>, @ViewBuilder row: @escaping (Item) -> Row
    ) -> some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                if item.id != items.first?.id { Divider() }
                row(item)
            }
        }
    }
}

extension GlobalSearchSort {
    fileprivate var title: LocalizedStringKey {
        switch self {
        case .relevance: LocalizedStringKey("Relevance")
        case .newest: LocalizedStringKey("Newest first")
        case .oldest: LocalizedStringKey("Oldest first")
        }
    }
}
