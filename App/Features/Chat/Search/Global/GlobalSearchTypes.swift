import ChahuaAPI
import Foundation

enum GlobalSearchCategory: String, CaseIterable, Identifiable {
    case all, messages, chats, people

    var id: Self { self }
}

enum GlobalSearchSort: CaseIterable, Hashable {
    case relevance, newest

    var apiSort: MessageSearchSort {
        switch self {
        case .relevance: .relevance
        case .newest: .newest
        }
    }
}

enum GlobalSearchDestination {
    case chat(String)
    case thread(chatID: String, rootID: MessageID)
    case message(MessageResponse)
    case person(Int32)
    case createGroup
    case joinGroup
}

struct GlobalSearchChat: Identifiable {
    enum Kind {
        case group(memberCount: Int?)
        case directMessage
    }

    let id: String
    let name: String
    let kind: Kind
    var avatarURL: String? = nil
    var peer: MemberSummary? = nil
}

struct GlobalSearchPerson: Identifiable {
    enum Relationship {
        case notFriend, requested, friend
    }

    let id: String
    let name: String
    let handle: String
    let relationship: Relationship?
    var avatarURL: String? = nil
}

struct GlobalSearchThread: Identifiable {
    let id: String
    let title: String
    let chat: String
    let replyCount: Int
    let author: String
    var chatID: String? = nil
    var rootID: MessageID? = nil
    var avatarURL: String? = nil
}

enum GlobalSearchSuggestion: Identifiable {
    case person(GlobalSearchPerson)
    case chat(GlobalSearchChat)
    case thread(GlobalSearchThread)

    var id: String {
        switch self {
        case .person(let person): person.id
        case .chat(let chat): chat.id
        case .thread(let thread): thread.id
        }
    }

    var name: String {
        switch self {
        case .person(let person): person.name
        case .chat(let chat): chat.name
        case .thread(let thread): thread.title
        }
    }

    var draftKind: GlobalSearchFilterDraft.Kind {
        switch self {
        case .person: .sender
        case .chat, .thread: .conversation
        }
    }
}

struct GlobalSearchMessage: Identifiable {
    let id: String
    let sender: String
    let chat: String
    let text: String
    let date: Date
    var source: MessageResponse? = nil
    var avatarURL: String? = nil
}

struct GlobalSearchCatalog {
    let chats: [GlobalSearchChat]
    let people: [GlobalSearchPerson]
    let threads: [GlobalSearchThread]
    let messages: [GlobalSearchMessage]
}

struct GlobalSearchSnapshot {
    enum Section: Hashable {
        case results(GlobalSearchCategory)
    }

    var chats: [GlobalSearchChat] = []
    var people: [GlobalSearchPerson] = []
    var threads: [GlobalSearchThread] = []
    var messages: [GlobalSearchMessage] = []

    func sections(for category: GlobalSearchCategory) -> [Section] {
        guard category == .all else { return count(in: category) > 0 ? [.results(category)] : [] }
        var sections: [Section] = []
        for category in [GlobalSearchCategory.chats, .people, .messages]
        where count(in: category) > 0 {
            sections.append(.results(category))
        }
        return sections
    }

    func count(in category: GlobalSearchCategory) -> Int {
        switch category {
        case .all:
            chats.count + people.count + threads.count + messages.count
        case .chats: chats.count + threads.count
        case .people: people.count
        case .messages: messages.count
        }
    }

    var isMixed: Bool {
        let hasChats = !chats.isEmpty || !threads.isEmpty
        return hasChats
            ? !people.isEmpty || !messages.isEmpty : !people.isEmpty && !messages.isEmpty
    }

    private func previews(_ selection: GlobalSearchCategory) -> Bool {
        selection == .all && isMixed
    }

    func visibleChats(for selection: GlobalSearchCategory) -> (
        chats: ArraySlice<GlobalSearchChat>, threads: ArraySlice<GlobalSearchThread>
    ) {
        guard previews(selection) else { return (chats[...], threads[...]) }
        let chatRows = chats.prefix(threads.isEmpty ? 3 : 2)
        return (chatRows, threads.prefix(3 - chatRows.count))
    }

    func visiblePeople(for selection: GlobalSearchCategory) -> ArraySlice<GlobalSearchPerson> {
        previews(selection) ? people.prefix(3) : people[...]
    }

    func visibleMessages(for selection: GlobalSearchCategory) -> ArraySlice<GlobalSearchMessage> {
        previews(selection) ? messages.prefix(3) : messages[...]
    }
}
