import ChahuaAPI
import Foundation

struct GlobalSearchRequest: Equatable {
    let keyword: String
    let category: GlobalSearchCategory
    let sort: GlobalSearchSort
    let chatID: String?
    let threadID: String?
    let senderUID: Int32?
    let after: Date?
    let before: Date?
    let attachment: GlobalSearchFilter.Attachment?

    init(
        keyword: String, category: GlobalSearchCategory, sort: GlobalSearchSort,
        filters: GlobalSearchFilters, calendar: Calendar
    ) {
        self.keyword = keyword
        self.category = filters.tokens.isEmpty ? category : .messages
        self.sort = sort
        var chatID: String?
        var threadID: String?
        var senderUID: Int32?
        for token in filters.tokens {
            guard case .suggestion(let suggestion) = token else { continue }
            switch suggestion {
            case .person(let person): senderUID = Int32(person.id)
            case .chat(let chat): chatID = chat.id
            case .thread(let thread):
                chatID = thread.chatID
                threadID = thread.rootID?.description
            }
        }
        self.chatID = chatID
        self.threadID = threadID
        self.senderUID = senderUID
        after = filters.dates.from.map { calendar.startOfDay(for: $0) }
        before = filters.dates.to.flatMap {
            calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: $0))
        }
        attachment = filters.attachment
    }

    var hasFilters: Bool {
        chatID != nil || senderUID != nil || after != nil || before != nil || attachment != nil
    }
    var wantsDirectory: Bool { !keyword.isEmpty && (category == .all || category == .chats) }
    var wantsPeople: Bool { !keyword.isEmpty && (category == .all || category == .people) }
    var isEmpty: Bool { keyword.isEmpty && !hasFilters }
    var wantsMessages: Bool {
        !isEmpty && (category == .all || category == .messages)
    }

    func messageQuery(offset: Int? = nil) -> FilteredSearchMessagesQuery {
        FilteredSearchMessagesQuery(
            q: keyword.isEmpty ? nil : keyword, chatID: chatID, threadID: threadID,
            senderUID: senderUID, after: after, before: before,
            hasAttachment: attachment == .attachment, hasLink: attachment == .link,
            sort: keyword.isEmpty ? nil : sort.apiSort, offset: offset
        )
    }
}

extension GlobalSearchPerson {
    init(member: MemberSummary) {
        self.init(
            id: String(member.uid), name: member.username ?? "#\(member.uid)", handle: "",
            relationship: nil, avatarURL: member.avatarUrl)
    }
}

extension GlobalSearchMessage {
    init(source: MessageResponse, chatName: String?) {
        let text: String
        if let message = source.message, !message.isEmpty {
            text = message
        } else if source.hasAttachments {
            text = AppLanguage.localized("Attachment")
        } else {
            text = AppLanguage.localized("Message")
        }
        self.init(
            id: source.id.description, sender: source.sender.name ?? "#\(source.sender.uid)",
            chat: chatName ?? AppLanguage.localized("Chat"), text: text,
            date: source.createdAt, source: source, avatarURL: source.sender.avatarUrl)
    }
}
