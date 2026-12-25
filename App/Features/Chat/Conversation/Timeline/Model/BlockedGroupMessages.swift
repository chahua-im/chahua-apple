import ChahuaAPI
import Foundation

/// A display-only run. Keep the original rows in the history window, not in the prompt.
struct BlockedMessageRun: Hashable {
    let ids: [MessageID]
    let expanded: Bool
    let replies: Int64?
}

extension TimelineRowsBuilder {
    func projectingBlockedGroups(_ rows: [TimelineRow], expanded: Set<MessageID>, threadID: String?)
        -> [TimelineRow]
    {
        guard display.hideBlockedGroupMessages, display.blockedGroupUsers?.isEmpty != true else {
            return rows
        }
        var result: [TimelineRow] = []
        result.reserveCapacity(rows.count)
        var index = rows.startIndex
        func blocked(_ index: Int) -> MessageResponse? {
            guard case .message(let row) = rows[index], let message = row.entry.remoteMessage,
                message.sender.uid != currentUserID, display.hidesGroupMessage(message)
            else { return nil }
            return message
        }
        while index < rows.endIndex {
            guard let first = blocked(index) else {
                result.append(rows[index])
                index += 1
                continue
            }
            let start = index
            var last = first
            let visible = expanded.contains(first.id)
            var ids = [first.id]
            index += 1
            if first.threadInfo == nil, first.id.description != threadID {
                while index < rows.endIndex, let next = blocked(index), next.threadInfo == nil,
                    next.id.description != threadID, expanded.contains(next.id) == visible
                {
                    ids.append(next.id)
                    last = next
                    index += 1
                }
            }
            let run = BlockedMessageRun(
                ids: ids, expanded: visible,
                replies: threadID == nil ? first.threadInfo?.replyCount : nil)
            // The last covered ID advances ordinary reads across the collapsed range.
            let prompt = MessageResponse(
                id: last.id, chatId: last.chatId, clientGeneratedId: last.clientGeneratedId,
                messageType: .system, sender: last.sender, createdAt: last.createdAt,
                replyRootId: last.replyRootId)
            result.append(
                .message(
                    .init(
                        entry: .remote(prompt), isOutgoing: false, groupPosition: .single,
                        showsSenderName: false, blockedGroup: run)))
            if visible { result.append(contentsOf: rows[start..<index]) }
        }
        return result
    }
}

extension TimelineSystemMessageContent {
    init(blocked run: BlockedMessageRun) {
        let title =
            run.expanded
            ? AppLanguage.localized("Hide blocked messages")
            : AppLanguage.localized("Show blocked messages (\(run.ids.count))")
        var text = title
        var links = [
            Link(range: NSRange(location: 0, length: title.utf16.count), target: .blocked(run))
        ]
        if let count = run.replies, let id = run.ids.first {
            let label =
                count == 1
                ? AppLanguage.localized("1 reply") : AppLanguage.localized("\(count) replies")
            text += " · "
            links.append(
                .init(
                    range: NSRange(location: text.utf16.count, length: label.utf16.count),
                    target: .blockedThread(id)))
            text += label
        }
        self.text = text
        actorRange = .init(location: 0, length: 0)
        self.links = links
    }
}
