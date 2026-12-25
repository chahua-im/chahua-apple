import ChahuaAPI

/// Only the loaded tail of this conversation participates. Reading backwards
/// gives the newest profile for each speaker without sorting the timeline.
struct ComposerMentionHistory {
    static let limit = 8
    private(set) var speakers: [MemberResponse] = []
    private(set) var departed: Set<Int32> = []

    init(
        _ messages: [MessageResponse] = [], deletedIDs: Set<MessageID> = [],
        display: ConversationDisplayValues = .init()
    ) {
        var seen: Set<Int32> = []
        var rejoined: Set<Int32> = []
        for message in messages.suffix(100).reversed() {
            guard !message.isDeleted, !deletedIDs.contains(message.id),
                !display.hidesGroupMessage(message)
            else { continue }
            let sender = message.sender
            if message.messageType == .system {
                guard let kind = message.systemKind, kind.isMembership else { continue }
                let uid =
                    kind == .memberLeft || kind == .memberJoined
                    ? sender.uid : message.systemLinks?.uid
                guard let uid, !seen.contains(uid) else { continue }
                if kind == .memberLeft || kind == .memberRemoved {
                    // A later join restores search eligibility, not earlier speech.
                    seen.insert(uid)
                    if !rejoined.contains(uid) { departed.insert(uid) }
                } else {
                    rejoined.insert(uid)
                }
            } else if seen.insert(sender.uid).inserted {
                speakers.append(
                    .init(uid: sender.uid, username: sender.name, avatarUrl: sender.avatarUrl))
            }
        }
    }

    func matching(_ term: String, excluding accountID: Int32?) -> [MemberResponse] {
        speakers.filter {
            $0.uid != accountID
                && (term.isEmpty || $0.username?.lowercased().hasPrefix(term) == true)
        }
    }

    /// Freeze local ordering for the life of a query, but apply live eligibility
    /// to local, cached and late network results alike. Keyword results are definitive.
    func candidates(
        recent: [MemberResponse], remote: [MemberResponse]?, hasKeyword: Bool,
        accountID: Int32?, replySenderID: Int32?
    ) -> [MemberResponse] {
        var ordered: [MemberResponse] = []
        func add(_ member: MemberResponse) {
            guard member.uid != accountID, !departed.contains(member.uid),
                hasKeyword || member.uid != replySenderID,
                !ordered.contains(where: { $0.uid == member.uid })
            else { return }
            ordered.append(member)
        }
        for speaker in recent where speakers.contains(where: { $0.uid == speaker.uid }) {
            if let match = remote?.first(where: { $0.uid == speaker.uid }) {
                add(match)
            } else if !hasKeyword || remote == nil {
                add(speaker)
            }
            if ordered.count == Self.limit { return ordered }
        }
        for member in remote ?? [] {
            add(member)
            if ordered.count == Self.limit { break }
        }
        return ordered
    }
}
