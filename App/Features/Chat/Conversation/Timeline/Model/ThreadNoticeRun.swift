import ChahuaAPI
import Foundation

/// Only presentation folds; the history window, paging bounds and sync journal
/// retain every notice ID. Do not carry a blocked preview into the card.
struct ThreadNoticeRun: Hashable {
    struct Notice: Hashable {
        let sender: String
        let revived: Bool
        let days: Int64?
        let rootID: MessageID?
        let preview: MessagePreview?

        init(_ message: MessageResponse, display: ConversationDisplayValues) {
            sender =
                display.hidesGroupSender(message.sender.uid)
                ? AppLanguage.localized("[Blocked message]")
                : message.sender.name ?? AppLanguage.localized("User \(message.sender.uid)")
            revived = message.systemKind == .threadRevived
            let target = message.threadTargetPreview.flatMap {
                $0.id == message.systemLinks?.messageId ? $0 : nil
            }
            rootID = target?.id
            preview = target.flatMap { display.hidesGroupPreview($0) ? nil : $0 }
            if let interval = message.systemLinks?.threadIntervalDays {
                days = interval
            } else if !revived, let target {
                days = Int64(message.createdAt.timeIntervalSince(target.createdAt) / 86_400)
            } else {
                days = nil
            }
        }

        var reason: String {
            if days == 1 && !revived {
                return AppLanguage.localized("\(sender) started a thread on a day-old message")
            }
            if let days, days > 0 {
                return revived
                    ? AppLanguage.localized("\(sender) revived a thread after \(days) days")
                    : AppLanguage.localized(
                        "\(sender) started a thread on a message from \(days) days ago")
            }
            return revived
                ? AppLanguage.localized("\(sender) revived a thread")
                : AppLanguage.localized("\(sender) started a thread")
        }

        var excerpt: String {
            guard rootID != nil else {
                return AppLanguage.localized("This thread is no longer available.")
            }
            guard let preview else { return AppLanguage.localized("[Blocked message]") }
            if preview.isDeleted { return AppLanguage.localized("Original message deleted") }
            let text = messagePreview(preview)
            if text.isEmpty { return AppLanguage.localized("Message") }
            let prefix = text.prefix(80)
            return prefix.endIndex == text.endIndex ? text : String(prefix) + "…"
        }
    }

    let key: ConversationMessageStableKey
    let expanded: Bool
    var ids: [MessageID]
    var visible: [Notice]
}

extension TimelineSystemMessageContent {
    init(discussions run: ThreadNoticeRun) {
        var text = AppLanguage.localized("Discussion activity")
        actorRange = .init(location: 0, length: text.utf16.count)
        var links: [Link] = []
        for notice in run.visible {
            text += "\n"
            let start = text.utf16.count
            text += notice.reason + "\n" + notice.excerpt
            if let id = notice.rootID {
                links.append(
                    .init(
                        range: NSRange(location: start, length: text.utf16.count - start),
                        target: .discussion(id)))
            }
        }
        if run.ids.count > 2 {
            text += "\n"
            let label =
                run.expanded
                ? AppLanguage.localized("Show fewer discussions")
                : AppLanguage.localized("Show more discussions")
            links.append(
                .init(
                    range: NSRange(location: text.utf16.count, length: label.utf16.count),
                    target: .toggleDiscussions(run.key)))
            text += label
        }
        self.text = text
        self.links = links
    }
}

extension TimelineRowPresentation {
    var isDiscussionCard: Bool {
        guard case .message(let row) = self.row else { return false }
        return row.discussions != nil
    }
}
