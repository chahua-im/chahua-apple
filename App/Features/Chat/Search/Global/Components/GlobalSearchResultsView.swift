import SwiftUI

struct GlobalSearchResultsView: View {
    let snapshot: GlobalSearchSnapshot
    let query: String
    let category: GlobalSearchCategory
    @Binding var sort: GlobalSearchSort
    let showsSort: Bool
    let hasMoreMessages: Bool
    let onSelectCategory: (GlobalSearchCategory) -> Void
    let onActivate: (GlobalSearchDestination) -> Void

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
                    case .results(let type):
                        VStack(alignment: .leading, spacing: 4) {
                            sectionHeader(type)
                            resultRows(type)
                            if showsSeeAll(type) {
                                Button(seeAllTitle(type)) { onSelectCategory(type) }
                                    .padding(.vertical, 8)
                            }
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
                if type == .messages && showsSort {
                    Spacer(minLength: 8)
                    sortMenu.fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                sectionTitle(type)
                if type == .messages && showsSort { sortMenu }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func sectionTitle(_ type: GlobalSearchCategory) -> some View {
        let count = snapshot.count(in: type)
        if category == .all {
            HStack(spacing: 6) {
                Text(type.title).font(.headline)
                Text(count, format: .number).font(.subheadline).foregroundStyle(.secondary)
            }
            .accessibilityAddTraits(.isHeader)
        } else {
            countLabel(type, count: count)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func showsSeeAll(_ type: GlobalSearchCategory) -> Bool {
        category == .all && snapshot.isMixed
            && (snapshot.count(in: type) > 3 || (type == .messages && hasMoreMessages))
    }

    private func seeAllTitle(_ type: GlobalSearchCategory) -> LocalizedStringKey {
        switch type {
        case .chats: "See all chats"
        case .people: "See all people"
        case .all, .messages: "See all messages"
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
                    GlobalSearchChatRow(chat: chat, query: query) { onActivate(.chat(chat.id)) }
                }
                if !chats.isEmpty && !threads.isEmpty { Divider() }
                rows(threads) { thread in
                    GlobalSearchThreadRow(thread: thread, query: query) {
                        if let chatID = thread.chatID, let rootID = thread.rootID {
                            onActivate(.thread(chatID: chatID, rootID: rootID))
                        }
                    }
                }
            }
        case .people:
            rows(snapshot.visiblePeople(for: category)) { person in
                GlobalSearchPersonRow(person: person, query: query) {
                    if let uid = Int32(person.id) { onActivate(.person(uid)) }
                }
            }
        case .messages:
            rows(snapshot.visibleMessages(for: category)) { message in
                GlobalSearchMessageRow(message: message, query: query) {
                    if let source = message.source { onActivate(.message(source)) }
                }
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
        }
    }
}
