import Foundation

struct HTTPRequestSpec: Sendable {
    var method: HTTPMethod
    var path: [String]
    var query: [URLQueryItem] = []
    var body: Data?
    var contentType: String?
    var requiresAuth = true
    var allowsTokenRefresh = true
    var headers: [String: String] = [:]
    var capturesRetryAfter = false
    var interactivePage = false

    private static let segmentCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    func encodedPath() throws -> String {
        try "/"
            + path.map { segment in
                guard
                    let encoded = segment.addingPercentEncoding(
                        withAllowedCharacters: Self.segmentCharacters)
                else {
                    throw APIError.encoding(description: "Unable to encode URL path segment.")
                }
                return encoded
            }.joined(separator: "/")
    }

    // Always return a literal; no path segment or query content may reach the diagnostics sink.
    var diagnosticRoute: StaticString {
        switch path.first {
        case "attachments": return "/attachments"
        case "auth":
            switch path.count == 2 ? path[1] : nil {
            case "dev-session": return "/auth/dev-session"
            case "refresh": return "/auth/refresh"
            default: return "/auth"
            }
        case "blocks": return "/blocks"
        case "chats": return chatDiagnosticRoute
        case "friends": return "/friends"
        case "group": return "/group"
        case "invites": return "/invites"
        case "me": return "/me"
        case "messages": return "/messages/search"
        case "push": return "/push"
        case "saved-messages": return "/saved-messages"
        case "stickers": return "/stickers"
        case "threads": return "/threads"
        case "users": return "/users"
        default: return "other"
        }
    }

    private var chatDiagnosticRoute: StaticString {
        guard path.count > 2 else {
            switch path.count == 2 ? path[1] : nil {
            case "difference": return "/chats/difference"
            case "entries": return "/chats/entries"
            default: return "/chats"
            }
        }
        switch path[2] {
        case "messages":
            if path.count == 3, query.contains(where: { $0.name == "threadId" }) {
                return "/chats/{chatID}/messages (thread page)"
            }
            if path.count == 4, method == .get, path[3] == "search" {
                return "/chats/{chatID}/messages/search"
            }
            return "/chats/{chatID}/messages"
        case "read": return "/chats/{chatID}/read"
        case "unread": return "/chats/{chatID}/unread"
        case "read-receipt": return "/chats/{chatID}/read-receipt"
        case "mentions": return "/chats/{chatID}/mentions"
        case "reactions":
            return path.count == 4 && path[3] == "read"
                ? "/chats/{chatID}/reactions/read" : "/chats/{chatID}/reactions"
        case "threads":
            switch path.count == 5 ? path[4] : nil {
            case "messages": return "/chats/{chatID}/threads/{threadID}/messages"
            case "read": return "/chats/{chatID}/threads/{threadID}/read"
            case "read-state": return "/chats/{chatID}/threads/{threadID}/read-state"
            default: return "/chats/{chatID}/threads"
            }
        default: return "/chats"
        }
    }

    static func json<Body: Encodable>(
        _ method: HTTPMethod,
        _ path: [String],
        query: [URLQueryItem] = [],
        body: Body,
        requiresAuth: Bool = true,
        allowsTokenRefresh: Bool = true,
        headers: [String: String] = [:],
        capturesRetryAfter: Bool = false
    ) throws -> HTTPRequestSpec {
        do {
            return HTTPRequestSpec(
                method: method,
                path: path,
                query: query,
                body: try JSONCoding.encoder.encode(body),
                contentType: "application/json",
                requiresAuth: requiresAuth,
                allowsTokenRefresh: allowsTokenRefresh,
                headers: headers,
                capturesRetryAfter: capturesRetryAfter
            )
        } catch {
            throw APIError.encoding(description: String(describing: error))
        }
    }
}
