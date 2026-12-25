import ChahuaAPI

/// The down-arrow badge follows observed ends, before account-level reads are committed.
/// Only IDs are retained across paging. A partial history cannot reduce a capped server count.
struct TimelineUnreadProgress {
    private static let cap = 1_000
    private var ids: [MessageID] = []
    private var complete = false
    private var observed: [MessageID] = []
    var through: MessageID? { observed.last }
    private var lastAttempt: MessageID?
    private var revision: Int?

    mutating func observe(_ id: MessageID) {
        guard through.map({ $0 < id }) ?? true else { return }
        observed.append(id)
        if observed.count > Self.cap { observed.removeFirst() }
    }

    mutating func recall(_ deleted: Set<MessageID>) {
        guard !observed.isEmpty else { return }
        observed.removeAll { deleted.contains($0) }
        ids.removeAll { deleted.contains($0) }
        if through == nil || (complete && count(through: through) == 0) {
            complete = false
            ids.removeAll(keepingCapacity: true)
        }
        revision = nil
    }

    mutating func includeArrival(_ id: MessageID) {
        guard complete, let through, id > through else { return }
        let index = count(through: id)
        guard index == 0 || ids[index - 1] != id else { return }
        if ids.count - count(through: through) >= Self.cap {
            complete = false
        } else {
            ids.insert(id, at: index)
        }
    }

    mutating func submitted(_ id: MessageID) { lastAttempt = id }

    mutating func update(
        _ window: TimelineWindow, revision: Int, root: MessageID?, deleted: Set<MessageID>
    ) {
        guard let through, self.revision != revision, !window.isSaved else { return }
        self.revision = revision
        guard window.index(ofServerID: through) != nil else {
            let end = count(through: through)
            if ids.count - end > Self.cap {
                ids.removeSubrange(end...)
                complete = false
            }
            if end > Self.cap { ids.removeFirst(end - Self.cap) }
            return
        }
        if complete && !window.isAtLiveEdge {
            let end = count(through: through)
            if end > 0 && ids[end - 1] == through { return }
        }
        let prior = window.olderCursor.map { count(through: $0, inclusive: false) } ?? 0
        if window.isAtLiveEdge || prior == 0 {
            ids.removeAll(keepingCapacity: true)
        } else {
            ids.removeSubrange(prior...)
            if ids.count > Self.cap { ids.removeFirst(ids.count - Self.cap) }
        }
        for message in window.messages
        where message.id != root && !message.isDeleted
            && !message.isThreadNotice && message.audioPending != true
            && !deleted.contains(message.id)
        {
            if let last = ids.last, message.id <= last { continue }
            ids.append(message.id)
        }
        complete = window.isAtLiveEdge
    }

    func remaining(_ count: Int64, after boundary: MessageID?) -> Int64 {
        guard let through, let boundary, boundary < through else { return count }
        let end = self.count(through: through)
        if complete { return min(Int64(Self.cap), Int64(ids.count - end)) }
        guard count < Self.cap else { return count }
        return max(0, count - Int64(end - self.count(through: boundary)))
    }

    func needsFlush(after boundary: MessageID?) -> Bool {
        count(through: through) - max(count(through: boundary), count(through: lastAttempt)) >= 100
    }

    private func count(through id: MessageID?, inclusive: Bool = true) -> Int {
        guard let id else { return 0 }
        var low = 0
        var high = ids.count
        while low < high {
            let middle = (low + high) / 2
            if ids[middle] < id || (inclusive && ids[middle] == id) {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}
