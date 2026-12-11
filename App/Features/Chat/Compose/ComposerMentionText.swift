import ChahuaMarkdown
import Foundation

struct ComposerMentionQuery: Equatable {
    let query: String
    let range: NSRange
}

enum ComposerMentionKey {
    case up, down, accept, dismiss
}

enum ComposerMentionTarget: Hashable {
    case member(Int32)
    case everyone

    var wireToken: String {
        switch self {
        case .member(let uid): "@[uid:\(uid)]"
        case .everyone: EveryoneMention.token
        }
    }
}

/// Each insertion owns an identity, even when two mentions have identical names.
/// Undo metadata retains these objects, never reconstructing targets from names.
final class ComposerMentionSpan: NSObject, NSCopying {
    let target: ComposerMentionTarget
    let text: String
    var isValid = true

    init(target: ComposerMentionTarget, label: String) {
        self.target = target
        text = "@" + label
    }

    func copy(with zone: NSZone? = nil) -> Any { self }
}

enum ComposerMentionText {
    static let attribute = NSAttributedString.Key("ChahuaComposerMention")

    static func expand(_ wireText: String, names: [Int32: String], everyoneName: String?)
        -> NSAttributedString
    {
        let text = wireText as NSString
        let code = EveryoneMention.codeRanges(in: wireText)
        var mentions: [(NSRange, ComposerMentionTarget, String)] = []
        for match in MessageMentions.pattern.matches(
            in: wireText, range: NSRange(location: 0, length: text.length))
        {
            guard let uid = Int32(text.substring(with: match.range(at: 1))),
                !isInCode(match.range.location, regions: code)
            else { continue }
            mentions.append((match.range, .member(uid), names[uid] ?? "User \(uid)"))
        }
        if let everyoneName {
            let allRanges = EveryoneMention.ranges(in: wireText)
            if !allRanges.isEmpty {
                mentions.append(contentsOf: allRanges.map { ($0, .everyone, everyoneName) })
                mentions.sort { $0.0.location < $1.0.location }
            }
        }
        guard !mentions.isEmpty else { return NSAttributedString(string: wireText) }
        let result = NSMutableAttributedString(string: "")
        var cursor = 0
        for (range, target, label) in mentions {
            result.append(
                NSAttributedString(
                    string: text.substring(
                        with: NSRange(location: cursor, length: range.location - cursor))))
            result.append(mention(target, label: label))
            cursor = NSMaxRange(range)
        }
        result.append(NSAttributedString(string: text.substring(from: cursor)))
        return result
    }

    static func mention(_ target: ComposerMentionTarget, label: String) -> NSAttributedString {
        let span = ComposerMentionSpan(target: target, label: label)
        return NSAttributedString(string: span.text, attributes: [attribute: span])
    }

    static func spans(in text: NSAttributedString) -> [(ComposerMentionSpan, NSRange)] {
        var spans: [(ComposerMentionSpan, NSRange)] = []
        let source = text.string as NSString
        text.enumerateAttribute(attribute, in: NSRange(location: 0, length: text.length)) {
            value, range, _ in
            if let span = value as? ComposerMentionSpan, span.isValid,
                source.substring(with: range) == span.text
            {
                spans.append((span, range))
            }
        }
        return spans
    }

    static func wireText(_ text: NSAttributedString) -> String {
        let mentions = spans(in: text)
        guard !mentions.isEmpty else { return text.string }
        let code = EveryoneMention.codeRanges(in: text.string)
        let result = NSMutableString(string: text.string)
        for (span, range) in mentions.reversed() where !isInCode(range.location, regions: code) {
            result.replaceCharacters(in: range, with: span.target.wireToken)
        }
        return result as String
    }

    static func replacement(
        for query: NSRange, in text: NSAttributedString,
        target: ComposerMentionTarget, label: String
    ) -> (range: NSRange, text: NSAttributedString, caret: Int) {
        let insertion = NSMutableAttributedString(attributedString: mention(target, label: label))
        insertion.append(NSAttributedString(string: " "))
        let originalCaret = query.location + insertion.length
        guard target == .everyone else { return (query, insertion, originalCaret) }

        let code = EveryoneMention.codeRanges(in: text.string)
        guard !isInCode(query.location, regions: code) else {
            return (query, insertion, originalCaret)
        }
        let styled = spans(in: text)
        var removals = styled.compactMap { span, range in
            span.target == .everyone && !isInCode(range.location, regions: code) ? range : nil
        }
        // A pasted or manually entered canonical token is active too, unless
        // it is part of a member's display name or lies inside code.
        removals.append(
            contentsOf: EveryoneMention.ranges(in: text.string).filter { range in
                !styled.contains { NSIntersectionRange($0.1, range).length > 0 }
            })
        removals.removeAll { NSIntersectionRange($0, query).length > 0 }
        guard !removals.isEmpty else { return (query, insertion, originalCaret) }

        let source = text.string as NSString
        removals = removals.map { range in
            let end = NSMaxRange(range)
            // Remove the space inserted with the old mention, not user-typed
            // punctuation or paragraph breaks.
            if end < source.length, source.character(at: end) == 0x20 {
                return NSRange(location: range.location, length: range.length + 1)
            }
            return range
        }
        let affected = removals.reduce(query, NSUnionRange)
        let replacement = NSMutableAttributedString(
            attributedString: text.attributedSubstring(from: affected))
        var caret = originalCaret
        for range in (removals + [query]).sorted(by: { $0.location > $1.location }) {
            let local = NSRange(location: range.location - affected.location, length: range.length)
            if range == query {
                replacement.replaceCharacters(in: local, with: insertion)
            } else {
                replacement.deleteCharacters(in: local)
                if range.location < query.location { caret -= range.length }
            }
        }
        return (affected, replacement, caret)
    }

    private static func isInCode(_ offset: Int, regions: [NSRange]) -> Bool {
        regions.contains { NSLocationInRange(offset, $0) }
    }

    static func query(in text: NSAttributedString, selection: NSRange) -> ComposerMentionQuery? {
        guard selection.length == 0, selection.location <= text.length else { return nil }
        let caret = selection.location
        guard
            !spans(in: text).contains(where: { _, range in
                caret > range.location && caret <= NSMaxRange(range)
            })
        else { return nil }
        let string = text.string as NSString
        var start = caret
        while start > 0 {
            let range = string.rangeOfComposedCharacterSequence(at: start - 1)
            let character = string.substring(with: range)
            if character.unicodeScalars.contains(
                where: CharacterSet.whitespacesAndNewlines.contains)
            {
                break
            }
            start = range.location
        }
        guard start < caret, string.substring(with: NSRange(location: start, length: 1)) == "@"
        else { return nil }
        let range = NSRange(location: start, length: caret - start)
        let term = string.substring(with: NSRange(location: start + 1, length: range.length - 1))
        guard !term.contains("@"), !term.contains("["), !term.contains("]") else { return nil }
        return ComposerMentionQuery(query: term, range: range)
    }
}
