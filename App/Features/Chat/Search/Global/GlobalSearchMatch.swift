import Foundation

/// The same comparison drives catalog matching and the bold ranges in result rows.
enum GlobalSearchMatch {
    static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    static func range(in text: String, for query: String, from start: String.Index? = nil) -> Range<
        String.Index
    >? {
        guard !query.isEmpty else { return nil }
        return text.range(
            of: query, options: options, range: (start ?? text.startIndex)..<text.endIndex)
    }
}

extension GlobalSearchCatalog {
    func matching(_ query: String) -> GlobalSearchSnapshot {
        guard !query.isEmpty else { return GlobalSearchSnapshot() }
        func matches(_ text: String) -> Bool {
            GlobalSearchMatch.range(in: text, for: query) != nil
        }
        return GlobalSearchSnapshot(
            chats: chats.filter { matches($0.name) },
            people: people.filter { matches($0.name) || matches($0.handle) },
            threads: threads.filter { matches($0.title) },
            messages: messages.filter { matches($0.text) }
        )
    }
}

extension GlobalSearchSort {
    func ordered(_ messages: [GlobalSearchMessage]) -> [GlobalSearchMessage] {
        guard self != .relevance else { return messages }
        return messages.sorted { left, right in
            if left.date == right.date { return left.id < right.id }
            return left.date > right.date
        }
    }
}
