import Foundation
import Observation

@Observable final class GlobalSearchQuerySelection {
    struct Request {
        let id = UUID()
        let offset: Int
    }

    var range: NSRange?
    private(set) var request: Request?

    func move(to offset: Int) {
        range = NSRange(location: offset, length: 0)
        request = Request(offset: offset)
    }
}

struct GlobalSearchFilterDraft {
    enum Kind: CaseIterable {
        case sender, conversation

        var prefix: String {
            switch self {
            case .sender: "from:@"
            case .conversation: "in:#"
            }
        }
    }

    let kind: Kind
    let range: Range<String.Index>
    let name: String

    init?(query: String, selection: NSRange?) {
        let selection = selection ?? NSRange(location: query.utf16.count, length: 0)
        guard selection.length == 0, let caret = Range(selection, in: query)?.lowerBound
        else { return nil }
        let start =
            query[..<caret].lastIndex(where: \.isWhitespace)
            .map { query.index(after: $0) } ?? query.startIndex
        let fragment = query[start..<caret]
        guard
            let kind = Kind.allCases.first(where: {
                fragment.range(of: $0.prefix, options: [.anchored, .caseInsensitive]) != nil
            })
        else { return nil }
        let end = query[caret...].firstIndex(where: \.isWhitespace) ?? query.endIndex
        self.kind = kind
        range = start..<end
        name = String(fragment.dropFirst(kind.prefix.count))
    }

    static func inserting(_ kind: Kind, in query: String, selection: NSRange?) -> (String, Int) {
        let range = selection.flatMap { Range($0, in: query) } ?? query.endIndex..<query.endIndex
        let before = query[..<range.lowerBound]
        let after = query[range.upperBound...]
        let leading = before.last.map { !$0.isWhitespace } == true ? " " : ""
        let trailing = after.first.map { !$0.isWhitespace } == true ? " " : ""
        let start = before + leading + kind.prefix
        return (start + trailing + after, start.utf16.count)
    }

    func committing(in query: String) -> (String, Int) {
        let before = query[..<range.lowerBound]
        let after = query[range.upperBound...]
        if before.isEmpty {
            return (String(after.drop(while: \.isWhitespace)), 0)
        }
        let suffix = after.drop(while: \.isWhitespace)
        if suffix.isEmpty {
            let text = before.trimmingCharacters(in: .whitespaces)
            return (text, text.utf16.count)
        }
        return (String(before + suffix), before.utf16.count)
    }
}
