import ChahuaAPI

/// The server page defines coverage, while the installed window includes any later
/// mutations replayed from the request journal. Pagination alone proves no deletion.
enum TimelineTargetChange {
    case live(RealtimeServerEvent)
    case recovered(ListMessagesResponse, query: ListMessagesQuery, window: TimelineWindow)

    enum Resolution {
        case unchanged, deleted
        case updated(MessageResponse)
    }

    func resolve(_ id: MessageID) -> Resolution {
        switch self {
        case .live(let event):
            switch event {
            case .messageUpdated(let message) where message.id == id:
                return message.isDeleted ? .deleted : .updated(message)
            case .messageDeleted(let message) where message.id == id:
                return .deleted
            case .message(let message) where message.id == id && message.isDeleted:
                return .deleted
            case .messagesBulkDeleted(let payload) where payload.messageIds.contains(id):
                return .deleted
            default: return .unchanged
            }
        case .recovered(let page, let query, let window):
            if let before = query.before, id >= before { return .unchanged }
            if let after = query.after, id <= after { return .unchanged }
            if let index = window.index(ofServerID: id) {
                let message = window.messages[index]
                return message.isDeleted ? .deleted : .updated(message)
            }
            // A thread page may contain replies alone. Its absence is not evidence
            // about the root in the parent chat.
            if query.threadID == id.description { return .unchanged }
            if page.olderCursor != nil, page.messages.first.map({ $0.id <= id }) != true {
                return .unchanged
            }
            if page.newerCursor != nil, page.messages.last.map({ $0.id >= id }) != true {
                return .unchanged
            }
            return .deleted
        }
    }

    func refreshedReply(_ reply: MessagePreview) -> MessagePreview {
        guard !reply.isDeleted else { return reply }
        switch resolve(reply.id) {
        case .unchanged: return reply
        case .updated(let message): return message.replyPreview
        case .deleted: return reply.redactedForDeletion()
        }
    }

    func publicationID(for session: PendingEditSession, senderID: Int32) -> MessageID? {
        switch self {
        case .live(.message(let message)), .live(.messageUpdated(let message)),
            .live(.messageDeleted(let message)):
            guard message.clientGeneratedId == session.clientGeneratedID,
                message.sender.uid == senderID,
                message.replyRootId == session.conversationKey.threadID
            else { return nil }
            return message.id
        case .recovered(let page, _, _):
            return page.messages.first {
                $0.clientGeneratedId == session.clientGeneratedID && $0.sender.uid == senderID
                    && $0.replyRootId == session.conversationKey.threadID
            }?.id
        default: return nil
        }
    }
}
