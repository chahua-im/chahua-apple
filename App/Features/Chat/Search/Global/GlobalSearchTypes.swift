import Foundation

enum GlobalSearchCategory: String, CaseIterable, Identifiable {
    case all, messages, chats, people

    var id: Self { self }
}

enum GlobalSearchSort: String, CaseIterable {
    case relevance, newest, oldest
}

struct GlobalSearchChat: Identifiable {
    enum Kind {
        case group(memberCount: Int)
        case directMessage
    }

    let id: String
    let name: String
    let kind: Kind
}

struct GlobalSearchPerson: Identifiable {
    enum Relationship {
        case notFriend, requested, friend
    }

    let id: String
    let name: String
    let handle: String
    let relationship: Relationship
}

struct GlobalSearchThread: Identifiable {
    let id: String
    let title: String
    let chat: String
    let replyCount: Int
    let author: String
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
}

struct GlobalSearchInvite: Identifiable {
    let code: String
    let link: String
    let group: String
    let memberCount: Int
    let inviter: String
    let description: String
    let expiry: Date

    var id: String { code }
}

struct GlobalSearchCatalog {
    let chats: [GlobalSearchChat]
    let people: [GlobalSearchPerson]
    let threads: [GlobalSearchThread]
    let messages: [GlobalSearchMessage]
    let invite: GlobalSearchInvite
}

struct GlobalSearchSnapshot {
    enum Section: Hashable {
        case invite
        case results(GlobalSearchCategory)
    }

    var chats: [GlobalSearchChat] = []
    var people: [GlobalSearchPerson] = []
    var threads: [GlobalSearchThread] = []
    var messages: [GlobalSearchMessage] = []
    var invite: GlobalSearchInvite?

    func sections(for category: GlobalSearchCategory) -> [Section] {
        guard category == .all else { return count(in: category) > 0 ? [.results(category)] : [] }
        var sections: [Section] = invite == nil ? [] : [.invite]
        for category in [GlobalSearchCategory.chats, .people, .messages]
        where count(in: category) > 0 {
            sections.append(.results(category))
        }
        return sections
    }

    func count(in category: GlobalSearchCategory) -> Int {
        switch category {
        case .all:
            chats.count + people.count + threads.count + messages.count + (invite == nil ? 0 : 1)
        case .chats: chats.count + threads.count
        case .people: people.count
        case .messages: messages.count
        }
    }

    func visibleChats(for selection: GlobalSearchCategory) -> (
        chats: ArraySlice<GlobalSearchChat>, threads: ArraySlice<GlobalSearchThread>
    ) {
        // Preserve the number of previews for each kind inside the merged section.
        selection == .all ? (chats.prefix(3), threads.prefix(3)) : (chats[...], threads[...])
    }

    func visiblePeople(for selection: GlobalSearchCategory) -> ArraySlice<GlobalSearchPerson> {
        selection == .all ? people.prefix(3) : people[...]
    }

    func visibleMessages(for selection: GlobalSearchCategory) -> ArraySlice<GlobalSearchMessage> {
        selection == .all ? messages.prefix(2) : messages[...]
    }
}
