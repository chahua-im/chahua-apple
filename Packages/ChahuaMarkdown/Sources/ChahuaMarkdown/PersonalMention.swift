import Foundation

/// Canonical personal mentions and their UTF-16 ranges in the original wire text.
public struct PersonalMention: Sendable, Equatable {
    public let uid: Int32
    public let range: NSRange

    private static let pattern = try! NSRegularExpression(pattern: #"@\[uid:([0-9]+)\]"#)

    public static func tokens(in text: String) -> [Self] {
        guard text.contains("@[uid:") else { return [] }
        let source = text as NSString
        let code = EveryoneMention.codeRanges(in: text)
        var region = 0
        return pattern.matches(in: text, range: NSRange(location: 0, length: source.length))
            .compactMap { match in
                while region < code.count, NSMaxRange(code[region]) <= match.range.location {
                    region += 1
                }
                guard region == code.count || match.range.location < code[region].location,
                    let uid = Int32(source.substring(with: match.range(at: 1)))
                else { return nil }
                return Self(uid: uid, range: match.range)
            }
    }

    public static func names(in text: String, known: [Int32: String]) -> [Int32: String] {
        guard !known.isEmpty else { return [:] }
        var names: [Int32: String] = [:]
        for token in tokens(in: text) {
            if let name = known[token.uid], !name.isEmpty { names[token.uid] = name }
        }
        return names
    }
}
