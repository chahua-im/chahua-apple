import ChahuaAPI
import ChahuaMarkdown
import Foundation

enum MessageMentions {
    static let pattern = try! NSRegularExpression(pattern: #"@\[uid:(\d+)\]"#)
    static var everyoneName: String { AppLanguage.localized("Everyone Mention") }

    static func names(in mentions: [MentionInfo]) -> [Int32: String] {
        var names: [Int32: String] = [:]
        for mention in mentions {
            if let name = mention.username, !name.isEmpty { names[mention.uid] = name }
        }
        return names
    }

    /// Copy keeps the source formatting and links, unlike a flattened preview.
    /// Share the editor's token grammar and the displayed missing-name fallback.
    static func plainText(
        _ text: String, mentions: [MentionInfo], mentionsEveryone: Bool = false
    ) -> String {
        let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let everyone = mentionsEveryone ? EveryoneMention.ranges(in: text) : []
        guard !matches.isEmpty || !everyone.isEmpty else { return text }
        let names = names(in: mentions)
        let source = text as NSString
        let result = NSMutableString(string: text)
        let personal = matches.compactMap { match -> (NSRange, String)? in
            guard let uid = Int32(source.substring(with: match.range(at: 1))) else { return nil }
            return (match.range, "@\(names[uid] ?? "User \(uid)")")
        }
        let group = everyone.map { ($0, "@" + everyoneName) }
        for (range, label) in (personal + group).sorted(by: { $0.0.location > $1.0.location }) {
            result.replaceCharacters(in: range, with: label)
        }
        return result as String
    }

}
