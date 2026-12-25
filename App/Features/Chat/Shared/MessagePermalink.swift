import ChahuaAPI
import Foundation

/// Direct browser routes use decimal IDs, unlike compact message permalinks.
struct ChatPermalink: Equatable {
    let chatID: String
    let threadID: MessageID?

    init?(url: URL) {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 3 || parts.count == 5, parts[0] == "chats", parts[1] == "chat",
            let chat = Self.id(parts[2])
        else { return nil }
        chatID = String(chat)
        if parts.count == 5 {
            guard parts[3] == "thread", let root = Self.id(parts[4]) else { return nil }
            threadID = MessageID(root)
        } else {
            threadID = nil
        }
    }

    private static func id(_ value: String) -> UInt64? {
        guard value.utf8.allSatisfy({ (48...57).contains($0) }),
            let number = Int64(value), number > 0
        else { return nil }
        return UInt64(number)
    }
}

/// The PWA `/m/:encoded` wire format: two unsigned 64-bit IDs in network byte order.
/// A reply's thread is resolved from its authoritative message, never encoded separately.
struct MessagePermalink: Hashable, Sendable {
    let chatID: String
    let messageID: MessageID

    init?(chatID: String, messageID: MessageID) {
        guard let chat = UInt64(chatID), chat > 0, messageID.rawValue > 0 else { return nil }
        self.chatID = String(chat)
        self.messageID = messageID
    }

    init?(url: URL) {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 2, parts[0] == "m" else { return nil }
        let encoded = parts[1]
        guard encoded.count == 22,
            encoded.utf8.allSatisfy({ byte in
                (65...90).contains(byte) || (97...122).contains(byte)
                    || (48...57).contains(byte) || byte == 45 || byte == 95
            })
        else { return nil }
        let base64 =
            encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "=="
        guard let bytes = Data(base64Encoded: base64), bytes.count == 16 else { return nil }
        let chat = bytes.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let message = bytes.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        self.init(chatID: String(chat), messageID: MessageID(message))
    }

    var url: URL {
        var bytes = Data(capacity: 16)
        for value in [UInt64(chatID)!, messageID.rawValue] {
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8(truncatingIfNeeded: value >> shift))
            }
        }
        let encoded = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        var components = URLComponents(
            url: AppConfiguration.applicationURL, resolvingAgainstBaseURL: false)!
        components.path = "/m/\(encoded)"
        components.query = nil
        components.fragment = nil
        return components.url!
    }
}
