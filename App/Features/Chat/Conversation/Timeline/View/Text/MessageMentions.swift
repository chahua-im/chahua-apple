import ChahuaAPI
import ChahuaMarkdown
import Foundation

enum MessageMentions {
    static func label(_ uid: Int32, name: String?) -> String {
        if let name, !name.isEmpty { return name }
        return AppLanguage.localized("User \(uid)")
    }
    static var everyoneName: String { AppLanguage.localized("Everyone Mention") }

    /// Older cached messages can carry recipient metadata for a literal in code.
    static func notifies(_ uid: Int32, in message: MessageResponse) -> Bool {
        guard message.forwardedFrom == nil else { return false }
        let personal = message.mentions.contains { $0.uid == uid }
        let everyone = message.sender.uid != uid && message.metadata?.mentionsEveryone == true
        guard personal || everyone else { return false }
        guard let text = message.message, text.contains("`") else { return true }
        return (personal && PersonalMention.tokens(in: text).contains { $0.uid == uid })
            || (everyone && !EveryoneMention.ranges(in: text).isEmpty)
    }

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
        let matches = PersonalMention.tokens(in: text)
        let everyone = mentionsEveryone ? EveryoneMention.ranges(in: text) : []
        guard !matches.isEmpty || !everyone.isEmpty else { return text }
        let names = names(in: mentions)
        let result = NSMutableString(string: text)
        let personal = matches.map { ($0.range, "@" + label($0.uid, name: names[$0.uid])) }
        let group = everyone.map { ($0, "@" + everyoneName) }
        for (range, label) in (personal + group).sorted(by: { $0.0.location > $1.0.location }) {
            result.replaceCharacters(in: range, with: label)
        }
        return result as String
    }

}
