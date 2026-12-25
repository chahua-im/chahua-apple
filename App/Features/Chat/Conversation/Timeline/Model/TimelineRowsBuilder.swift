import ChahuaAPI
import Foundation

enum TimelineRowID: Hashable {
    case message(ConversationMessageStableKey)
    case dateSeparator(Int)
    case blockedHeader(MessageID)
    case unreadSeparator
}

enum TimelineGroupPosition: Hashable {
    case single
    case first
    case middle
    case last
}

enum TimelineMessageDisplayOption {
    case text
    case files
    case codeWrapping(Int)
    case discussions
}

struct TimelineMessageDisplayOptions: Hashable {
    var textExpanded = false
    var filesExpanded = false
    var discussionsExpanded = false
    var unwrappedCodeBlocks: Set<Int> = []

    mutating func toggle(_ option: TimelineMessageDisplayOption) {
        switch option {
        case .text: textExpanded.toggle()
        case .files: filesExpanded.toggle()
        case .discussions: discussionsExpanded.toggle()
        case .codeWrapping(let index):
            if !unwrappedCodeBlocks.insert(index).inserted { unwrappedCodeBlocks.remove(index) }
        }
    }
}

struct TimelineMessageRow: Hashable {
    let entry: ConversationTimelineEntry
    let isOutgoing: Bool
    let groupPosition: TimelineGroupPosition
    let showsSenderName: Bool
    var isRead = false
    var capturedReplyRedacted = false
    var blockedGroup: BlockedMessageRun?
    var discussions: ThreadNoticeRun?
    /// Only live conversation and thread timelines opt into interactive folding.
    var displayOptions: TimelineMessageDisplayOptions?
}

struct TimelineDateSeparatorRow: Hashable {
    let day: Date
    let ordinalDay: Int
}

enum TimelineRow: Hashable, Identifiable {
    case message(TimelineMessageRow)
    case dateSeparator(TimelineDateSeparatorRow)
    case unreadSeparator

    var id: TimelineRowID {
        switch self {
        case .message(let row):
            if let run = row.blockedGroup, run.expanded, let first = run.ids.first {
                .blockedHeader(first)
            } else {
                .message(row.entry.stableKey)
            }
        case .dateSeparator(let row): .dateSeparator(row.ordinalDay)
        case .unreadSeparator: .unreadSeparator
        }
    }

    var messageID: MessageID? {
        guard case .message(let row) = self else { return nil }
        return row.blockedGroup?.expanded == true ? nil : row.entry.serverID
    }

    var displayOptions: TimelineMessageDisplayOptions? {
        guard case .message(let row) = self else { return nil }
        return row.displayOptions
    }

    var stableMessageKey: ConversationMessageStableKey? {
        guard case .message(let row) = self else { return nil }
        return row.blockedGroup?.expanded == true ? nil : row.entry.stableKey
    }
}

struct TimelineRowsBuilder {
    var currentUserID: Int32

    var calendar: Calendar
    var capturedReplyRedactedIDs: Set<MessageID> = []
    var display = ConversationDisplayValues()
    func build(_ messages: [MessageResponse], unreadBeforeMessageID: MessageID? = nil)
        -> [TimelineRow]
    {
        build(
            messages.map(ConversationTimelineEntry.remote),
            unreadBeforeMessageID: unreadBeforeMessageID)
    }

    /// `entries` are confirmed messages in server order followed by pending sends.
    func build(
        _ entries: [ConversationTimelineEntry], unreadBeforeMessageID: MessageID? = nil,
        readReceiptID: MessageID? = nil, rootReadReceiptID: MessageID? = nil,
        threadID: String? = nil,
        displayOptions: [ConversationMessageStableKey: TimelineMessageDisplayOptions]? = nil
    ) -> [TimelineRow] {
        guard !entries.isEmpty else { return [] }

        var rows: [TimelineRow] = []
        rows.reserveCapacity(entries.count * 2)

        var previousDay: Int?
        let unreadIndex = unreadBeforeMessageID.flatMap { id in
            entries.firstIndex { $0.serverID == id }
        }
        var nextRow = entries.startIndex
        for index in entries.indices where index >= nextRow {
            let entry = entries[index]
            let day = calendar.startOfDay(for: entry.createdAt)
            let ordinalDay = calendar.ordinality(of: .day, in: .era, for: day)!
            // Separators only advance: a pending send created on an earlier day (or a
            // cross-node timestamp at midnight) stays under the current separator rather
            // than emitting a second separator with the same row identity.
            if previousDay.map({ ordinalDay > $0 }) ?? true {
                rows.append(.dateSeparator(.init(day: day, ordinalDay: ordinalDay)))
                previousDay = ordinalDay
            }

            if index == unreadIndex { rows.append(.unreadSeparator) }
            if let message = entry.remoteMessage, message.isThreadNotice {
                let options = displayOptions.map { $0[entry.stableKey] ?? .init() }
                var run = ThreadNoticeRun(
                    key: entry.stableKey, expanded: options?.discussionsExpanded == true,
                    ids: [message.id], visible: [.init(message, display: display)])
                nextRow = index + 1
                while nextRow < entries.endIndex, nextRow != unreadIndex,
                    let next = entries[nextRow].remoteMessage, next.isThreadNotice,
                    calendar.isDate(next.createdAt, inSameDayAs: day)
                {
                    run.ids.append(next.id)
                    if run.expanded || run.ids.count <= 2 {
                        run.visible.append(.init(next, display: display))
                    }
                    nextRow += 1
                }
                rows.append(
                    .message(
                        .init(
                            entry: entry, isOutgoing: false, groupPosition: .single,
                            showsSenderName: false, discussions: run, displayOptions: options)))
                continue
            }
            // A visible separator starts a new run even when the sender is unchanged.
            let groupedWithPrevious =
                index > entries.startIndex && index != unreadIndex
                && grouped(entries[index - 1], entry)
            let groupedWithNext =
                index < entries.index(before: entries.endIndex) && index + 1 != unreadIndex
                && grouped(entry, entries[index + 1])
            let groupPosition = groupPosition(
                groupedWithPrevious: groupedWithPrevious,
                groupedWithNext: groupedWithNext
            )
            let isOutgoing = entry.senderID == currentUserID
            // Identity preferences are presentation inputs, not grouping rules.
            let showsSenderName =
                entry.messageType != .system
                && (groupPosition == .single || groupPosition == .first)
            rows.append(
                .message(
                    .init(
                        entry: entry,
                        isOutgoing: isOutgoing,
                        groupPosition: groupPosition,
                        showsSenderName: showsSenderName,
                        isRead: isOutgoing
                            && entry.remoteMessage.map { message in
                                let receipt =
                                    threadID != nil && message.replyRootId == nil
                                    ? rootReadReceiptID : readReceiptID
                                return receipt.map { message.id <= $0 } ?? false
                            } == true,
                        capturedReplyRedacted: entry.serverID.map {
                            capturedReplyRedactedIDs.contains($0)
                        } ?? false,
                        displayOptions: displayOptions.map { $0[entry.stableKey] ?? .init() }
                    )))
        }

        return rows
    }

    private func grouped(_ earlier: ConversationTimelineEntry, _ later: ConversationTimelineEntry)
        -> Bool
    {
        guard earlier.senderID == later.senderID,
            earlier.messageType != .system,
            later.messageType != .system,
            calendar.isDate(earlier.createdAt, inSameDayAs: later.createdAt)
        else { return false }
        return true
    }

    private func groupPosition(
        groupedWithPrevious: Bool,
        groupedWithNext: Bool
    ) -> TimelineGroupPosition {
        switch (groupedWithPrevious, groupedWithNext) {
        case (false, false): .single
        case (false, true): .first
        case (true, true): .middle
        case (true, false): .last
        }
    }
}
