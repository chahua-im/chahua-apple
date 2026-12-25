import Foundation

/// Only new writes are subject to the limit. Never truncate a draft or a historical message.
public enum MessageTextPolicy {
    public static let warningBytes = 12 * 1024
    public static let maximumBytes = 64 * 1024

    public static func validate(_ wireText: String?) throws {
        if let wireText, wireText.utf8.count > maximumBytes {
            throw MessageCompositionError.messageTooLarge
        }
    }

    public struct Prompt: Equatable, Sendable {
        public let wireText: String
        public let oversized: Bool
        public let fileName: String?

        /// The visible text is supplied only for new, attachment-free messages. Unlike
        /// the wire representation, the file retains whitespace and readable mentions.
        public init?(text: String, convertibleText: String? = nil, fallback: String = "") {
            let size = text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
            guard size > warningBytes else { return nil }
            wireText = text
            oversized = size > maximumBytes
            fileName = convertibleText.map {
                MessageTextPolicy.fileName(for: $0, fallback: fallback)
            }
        }
    }

    static func fileName(for text: String, fallback: String, now: Date = Date()) -> String {
        if let title = title(in: text) { return title + ".txt" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return fallback + "-" + formatter.string(from: now) + ".txt"
    }

    private static func title(in text: String) -> String? {
        // Bound Markdown parsing even for a single line covering the entire input.
        guard let start = text.unicodeScalars.firstIndex(where: { !$0.properties.isWhitespace })
        else { return nil }
        let prefix = text.utf16[start...].prefix(2049).prefix { $0 != 10 && $0 != 13 }
        let truncated = prefix.count > 2048
        let line = String(decoding: prefix.prefix(2048), as: UTF16.self)
            .replacingOccurrences(of: #"^(?:>\s*)+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^(?:#{1,6}|\*)\s+"#, with: "", options: .regularExpression)
        guard !line.hasPrefix("```"), !line.hasPrefix("~~~") else { return nil }
        let url = #"(?i)^<?(?:https?://|www\.)"#
        // Never expose a destination when truncation leaves a partial Markdown link.
        if truncated, line.contains("[") || line.range(of: url, options: .regularExpression) != nil
        {
            return nil
        }
        guard
            let parsed = try? AttributedString(
                markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return nil }
        let title = String(parsed.characters)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard title.range(of: url + #"\S+>?$"#, options: .regularExpression) == nil else {
            return nil
        }
        let safe =
            title
            .replacingOccurrences(
                of: #"[\p{Cc}\p{Bidi_Control}]"#, with: "", options: .regularExpression
            )
            .replacingOccurrences(of: #"[\\/:*?"<>|]+"#, with: "-", options: .regularExpression)
            .replacingOccurrences(of: #"^[. ]+"#, with: "", options: .regularExpression)
        var name = ""
        for character in safe.prefix(24) {
            guard name.utf8.count + character.utf8.count <= 251 else { break }
            name.append(character)
        }
        while name.last == "." || name.last == " " { name.removeLast() }
        guard
            name.range(of: #"[\p{L}\p{N}\p{Extended_Pictographic}]"#, options: .regularExpression)
                != nil,
            name.range(
                of: #"(?i)^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)"#,
                options: .regularExpression) == nil
        else { return nil }
        return name
    }
}

public enum MessageCompositionError: Error, Sendable, Equatable {
    case messageTooLarge
    case mixedAttachments
}

extension APIError {
    public var isMessageTooLarge: Bool {
        struct Detail: Decodable { let reason: String }
        guard case .http(status: 400, body: let body) = self else { return false }
        return (try? JSONDecoder().decode(Detail.self, from: body))?.reason == "messageTooLarge"
    }
}
