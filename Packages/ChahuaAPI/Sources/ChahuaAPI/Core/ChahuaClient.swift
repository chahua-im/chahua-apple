import Foundation
import os

/// Actor-backed production implementation of `ChahuaAPIClient`.
///
/// A client owns one bearer-token session. Authenticate it once, then share that
/// instance across callers. Authenticated requests refresh a rejected token once;
/// callers receiving `APIError.invalidToken` must clear their persisted session.
public actor ChahuaClient: ChahuaAPIClient, SessionAuthenticating, RealtimeConnectionProviding {
    private static let logger = Logger(subsystem: "app.chahua.chat", category: "http")
    private let configuration: ChahuaConfiguration
    private let session: URLSession
    private let onHTTPEvent: (@Sendable (String) -> Void)?
    private var token: String?
    private var storedToken: String?
    private var onRefresh: (@Sendable (String, String) async throws -> Void)?
    private var sessionAuthorized = true
    private var refreshTask: Task<String, any Error>?
    private var sessionGeneration = UUID()

    /// Creates a client with an optional already-validated token.
    ///
    /// Supply `session` only for deterministic transport tests. The default
    /// session disables URL caching and uses `configuration.requestTimeout`.
    /// `onHTTPEvent` receives redacted transport and decoding diagnostics, if supplied.
    public init(
        configuration: ChahuaConfiguration,
        token: String? = nil,
        session: URLSession? = nil,
        onHTTPEvent: (@Sendable (String) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.onHTTPEvent = onHTTPEvent
        self.token = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.storedToken = token
        if let session {
            self.session = session
        } else {
            let sessionConfiguration = URLSessionConfiguration.default
            sessionConfiguration.urlCache = nil
            sessionConfiguration.timeoutIntervalForRequest = configuration.requestTimeout
            self.session = URLSession(configuration: sessionConfiguration)
        }
    }

    public func authenticate(candidateJWT: String) async throws -> MeResponse {
        let generation = sessionGeneration
        let candidate = candidateJWT.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { throw APIError.invalidToken }
        let me = try await fetchMe(token: candidate)
        try checkSession(generation)
        installSessionToken(candidateJWT)
        return me
    }

    public func createDevSession(uid: Int32, clientID: String) async throws -> String {
        let generation = sessionGeneration
        guard uid > 0, !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.invalidResponse(statusCode: 400)
        }
        let spec = try HTTPRequestSpec.json(
            .post,
            ["auth", "dev-session"],
            body: DevSessionRequest(uid: uid),
            requiresAuth: false,
            allowsTokenRefresh: false,
            headers: ["X-Client-Id": clientID]
        )
        let (data, status, _) = try await execute(spec, token: nil)
        try checkSession(generation)
        guard status == 200 else { throw APIError.invalidResponse(statusCode: status) }
        let devSessionToken = try decodeAuthToken(data, status: status, spec: spec)
        installSessionToken(devSessionToken)
        return devSessionToken
    }

    /// Opens with the current HTTP session JWT and sends only the authentication frame.
    /// The lifecycle owner publishes its latest app state after opening completes.
    /// An existing refresh is shared, but opening a socket never starts a refresh.
    public func openRealtimeConnection(unreadSync: Int? = nil) async throws
        -> any RealtimeConnection
    {
        let generation = sessionGeneration
        guard sessionAuthorized else { throw CancellationError() }
        var connection: URLSessionRealtimeConnection?
        do {
            if let refreshTask { _ = try await refreshTask.value }
            try checkSession(generation)
            guard let token, !token.isEmpty else { throw APIError.invalidToken }
            let request = try webSocketRequest()
            let socket = session.webSocketTask(with: request)
            let opened = URLSessionRealtimeConnection(socket: socket)
            connection = opened
            socket.resume()
            try await opened.authenticate(ticket: token, messageSync: 1, unreadSync: unreadSync)
            try checkSession(generation)
            return opened
        } catch {
            if let connection { await connection.close() }
            try checkSession(generation)
            throw error
        }
    }

    public func reorderPins(_ order: PinOrderPayload) async throws -> PinOrderPayload {
        try await sessionRPC(
            order.threadRootId == nil ? "pins.reorder" : "pins.reorderForThread", params: order)
    }

    public func previewLinks(chatID: String, urls: [String]) async throws -> [MessageLinkPreview] {
        let generation = sessionGeneration
        guard sessionAuthorized else { throw CancellationError() }
        if let refreshTask { _ = try await refreshTask.value }
        try checkSession(generation)
        guard let token, !token.isEmpty else { throw APIError.invalidToken }
        let socket = session.webSocketTask(with: try webSocketRequest())
        let previews: [MessageLinkPreview] = try await SessionRPC.call(
            socket: socket, token: token, appVersion: configuration.appVersion,
            method: "messages.previewLinks", params: PreviewLinksParams(chatId: chatID, urls: urls),
            timeout: configuration.requestTimeout)
        try checkSession(generation)
        return previews
    }

    public func createStickerFromMessage(
        packID: String, chatID: String, messageID: MessageID, emoji: String?, name: String?
    ) async throws -> MessageStickerResponse {
        try await sessionRPC(
            "stickers.createFromMessage",
            params: CreateMessageStickerParams(
                packId: packID, chatId: chatID, messageId: messageID, emoji: emoji, name: name))
    }

    public func searchStickers(query: String, emojis: [String], limit: Int, offset: Int)
        async throws -> StickerSearchResponse
    {
        try await sessionRPC(
            "stickers.search",
            params: StickerSearchParams(
                q: query, emojis: emojis, limit: limit, offset: offset))
    }

    public func stickerSearchShortcuts() async throws -> StickerSearchShortcutsResponse {
        try await sessionRPC("stickers.searchShortcuts", params: [String: String]())
    }

    public func sendForward(_ params: SendForwardParams) async throws -> SendForwardResponse {
        try await sessionRPC("messages.sendForward", params: params)
    }

    public func privacyExceptions(kind: PrivacyExceptionKind) async throws
        -> PrivacyExceptionsResponse
    {
        try await sessionRPC("privacy.listExceptions", params: PrivacyKindParams(kind: kind))
    }

    private struct ThreadMuteParams: Encodable, Sendable {
        let chatId: String
        let threadRootId: String
        let muted: Bool
    }

    public func setThreadMuted(chatID: String, threadID: String, muted: Bool) async throws {
        let _: EmptyRPCResult = try await sessionRPC(
            "threads.setMuted",
            params: ThreadMuteParams(chatId: chatID, threadRootId: threadID, muted: muted))
    }

    public func clearPrivacyExceptions(kind: PrivacyExceptionKind) async throws {
        let _: EmptyRPCResult = try await sessionRPC(
            "privacy.clearExceptions", params: PrivacyKindParams(kind: kind))
    }

    public func privacyFriends() async throws -> PrivacyFriendsResponse {
        try await sessionRPC("friends.list", params: PrivacyEmptyParams())
    }

    public func userProfile(uid: Int32) async throws -> MemberSummary {
        try await sessionRPC("users.get", params: UserProfileParams(uid: uid))
    }

    private func sessionRPC<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String, params: Params
    ) async throws -> Result {
        let generation = sessionGeneration
        guard sessionAuthorized else { throw CancellationError() }
        if let refreshTask { _ = try await refreshTask.value }
        try checkSession(generation)
        guard let token, !token.isEmpty else { throw APIError.invalidToken }
        do {
            let result: Result = try await SessionRPC.call(
                socket: session.webSocketTask(with: try webSocketRequest()),
                token: token, appVersion: configuration.appVersion,
                method: method, params: params, timeout: configuration.requestTimeout)
            try checkSession(generation)
            return result
        } catch {
            try checkSession(generation)
            throw error
        }
    }

    private struct InviteCardParams: Encodable, Sendable { let inviteCode: String }

    public func groupInviteCard(code: String) async throws -> GroupInviteCard {
        try await sessionRPC("invites.getCard", params: InviteCardParams(inviteCode: code))
    }

    private struct UserProfileParams: Encodable, Sendable {
        let uid: Int32
        var groupId: String?
    }

    public func profileDetails(uid: Int32, groupID: String?) async throws -> ProfileDetails {
        try await sessionRPC("users.get", params: UserProfileParams(uid: uid, groupId: groupID))
    }

    private struct CommonGroupsParams: Encodable, Sendable {
        let uid: Int32
        let after: String?
        let limit = 50
    }

    public func commonGroups(uid: Int32, after: String?) async throws -> SocialGroupsResponse {
        try await sessionRPC(
            "users.listCommonGroups", params: CommonGroupsParams(uid: uid, after: after))
    }
    private struct PrivacyKindParams: Encodable, Sendable { let kind: PrivacyExceptionKind }
    private struct PrivacyEmptyParams: Encodable, Sendable {}
    // JSON-RPC encodes Rust's unit result as null, not an empty response object.
    private struct EmptyRPCResult: Decodable, Sendable {
        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            guard container.decodeNil() else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "Expected null")
            }
        }
    }

    private struct PreviewLinksParams: Encodable, Sendable {
        let chatId: String
        let urls: [String]
    }

    private struct CreateMessageStickerParams: Encodable, Sendable {
        let packId: String
        let chatId: String
        let messageId: MessageID
        let emoji: String?
        let name: String?
    }

    private struct StickerSearchParams: Encodable, Sendable {
        let q: String
        let emojis: [String]
        let limit: Int
        let offset: Int
    }

    private func webSocketRequest() throws -> URLRequest {
        guard
            var components = URLComponents(
                url: configuration.baseURL, resolvingAgainstBaseURL: false)
        else { throw APIError.invalidBaseURL(configuration.baseURL) }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        default: throw APIError.invalidBaseURL(configuration.baseURL)
        }
        components.path += components.path.hasSuffix("/") ? "ws" : "/ws"
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        guard let url = components.url, components.host?.isEmpty == false else {
            throw APIError.invalidBaseURL(configuration.baseURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = configuration.requestTimeout
        if let userAgent = configuration.userAgent {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        return request
    }

    public func installStoredSession(
        _ token: String?, onRefresh: (@Sendable (String, String) async throws -> Void)?
    ) {
        installSessionToken(token)
        sessionAuthorized = false
        self.onRefresh = onRefresh
    }

    public func authorizeStoredSession(expectedToken: String) throws {
        try Task.checkCancellation()
        guard storedToken == expectedToken else { throw CancellationError() }
        sessionAuthorized = true
    }

    private func installSessionToken(_ token: String?) {
        sessionGeneration = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        storedToken = token
        self.token = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        onRefresh = nil
        sessionAuthorized = true
    }

    private func checkSession(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw CancellationError() }
    }

    public func me() async throws -> MeResponse {
        try await send(
            HTTPRequestSpec(method: .get, path: ["users", "me"]), decoding: MeResponse.self)
    }

    func send<Response: Decodable>(_ spec: HTTPRequestSpec, decoding: Response.Type) async throws
        -> Response
    {
        do {
            let generation = sessionGeneration
            let (data, status) = try await perform(spec)
            try checkSession(generation)
            return try decode(decoding, from: data, status: status, spec: spec)
        } catch {
            logFailure(spec, response: String(reflecting: Response.self), error: error)
            throw error
        }
    }

    func send(_ spec: HTTPRequestSpec) async throws {
        do {
            let generation = sessionGeneration
            _ = try await perform(spec)
            try checkSession(generation)
        } catch {
            logFailure(spec, response: "empty", error: error)
            throw error
        }
    }

    private func logFailure(_ spec: HTTPRequestSpec, response: String, error: Error) {
        let detail: String
        switch error {
        case is CancellationError:
            return
        case APIError.transport(let error):
            detail = "transport code=\(error.code.rawValue)"
        case APIError.http(let status, _), APIError.retryableHTTP(let status, _, _),
            APIError.invalidResponse(let status):
            detail = "HTTP status=\(status)"
        case APIError.decoding(let status, let description):
            detail = "decoding status=\(status) \(description)"
        case APIError.invalidToken:
            detail = "authentication rejected after refresh"
        case APIError.unauthorized:
            detail = "authentication required"
        case APIError.invalidBaseURL:
            detail = "invalid base URL"
        case APIError.encoding:
            detail = "request encoding failed"
        case APIError.unavailable:
            detail = "service unavailable"
        case APIError.unexpectedResponse:
            detail = "unexpected response"
        default:
            detail = "error type=\(String(reflecting: type(of: error)))"
        }
        // Only the static resource name is public: omit IDs, query values, headers, and bodies.
        Self.logger.error(
            "Request failed method=\(spec.method.rawValue, privacy: .public) resource=/\(spec.path.first ?? "", privacy: .public) response=\(response, privacy: .public) \(detail, privacy: .public)"
        )
    }

    private func perform(_ spec: HTTPRequestSpec) async throws -> (Data, Int) {
        let generation = sessionGeneration
        guard !spec.requiresAuth || sessionAuthorized || spec.path == ["users", "me"] else {
            throw CancellationError()
        }
        let initialToken = spec.requiresAuth ? token : nil
        let firstResponse = try await execute(spec, token: initialToken)
        try checkSession(generation)
        let response: (data: Data, status: Int, retryAfter: Date?)
        if firstResponse.status == 401, spec.allowsTokenRefresh, initialToken != nil {
            let refreshed: String
            do {
                if let token, initialToken != token {
                    refreshed = token
                } else {
                    refreshed = try await refreshedToken()
                }
            } catch {
                try checkSession(generation)
                throw error
            }
            try checkSession(generation)
            response = try await execute(spec, token: refreshed)
            try checkSession(generation)
            if response.status == 401 {
                token = nil
                throw APIError.invalidToken
            }
        } else {
            response = firstResponse
        }
        guard (200..<300).contains(response.status) else {
            if let retryAfter = response.retryAfter {
                throw APIError.retryableHTTP(
                    status: response.status, body: response.data, retryAfter: retryAfter)
            }
            throw APIError.http(status: response.status, body: response.data)
        }
        return (response.data, response.status)
    }

    private func execute(_ spec: HTTPRequestSpec, token: String?) async throws -> (
        data: Data, status: Int, retryAfter: Date?
    ) {
        let generation = sessionGeneration
        let request = try makeRequest(spec, token: token)
        let started = onHTTPEvent == nil ? nil : ContinuousClock.now
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if let started, let onHTTPEvent {
                let outcome: String
                if error is CancellationError {
                    outcome = "outcome=cancelled"
                } else if let error = error as? URLError {
                    outcome =
                        error.code == .cancelled
                        ? "outcome=cancelled"
                        : "outcome=transport_error code=\(error.code.rawValue)"
                } else {
                    outcome = "outcome=transport_error"
                }
                Self.recordHTTPAttempt(spec, started: started, outcome: outcome, to: onHTTPEvent)
            }
            try checkSession(generation)
            if error is CancellationError { throw CancellationError() }
            if let error = error as? URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw APIError.transport(error)
            }
            throw error
        }

        // Record the actual transport outcome before an invalidated session can discard it.
        let httpResponse = response as? HTTPURLResponse
        if let started, let onHTTPEvent {
            let outcome =
                httpResponse.map { "status=\($0.statusCode)" }
                ?? "outcome=unexpected_response"
            Self.recordHTTPAttempt(spec, started: started, outcome: outcome, to: onHTTPEvent)
        }
        try checkSession(generation)
        guard let httpResponse else { throw APIError.unexpectedResponse }
        let status = httpResponse.statusCode
        let retryAfter: Date? =
            if spec.capturesRetryAfter,
                status == 408 || status == 429 || (500...599).contains(status)
            {
                APIError.retryDate(from: httpResponse.value(forHTTPHeaderField: "Retry-After"))
            } else {
                nil
            }
        return (data, status, retryAfter)
    }

    private static func recordHTTPAttempt(
        _ spec: HTTPRequestSpec, started: ContinuousClock.Instant, outcome: String,
        to sink: (String) -> Void
    ) {
        let elapsed = started.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        sink(
            "\(spec.method.rawValue) \(spec.diagnosticRoute) \(outcome) duration_ms=\(milliseconds)"
        )
    }

    private func makeRequest(_ spec: HTTPRequestSpec, token: String?) throws -> URLRequest {
        guard
            var components = URLComponents(
                url: configuration.baseURL, resolvingAgainstBaseURL: false)
        else {
            throw APIError.invalidBaseURL(configuration.baseURL)
        }
        let path = try spec.encodedPath()
        components.percentEncodedPath =
            components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast()) + path
            : components.percentEncodedPath + path
        components.queryItems = spec.query.isEmpty ? nil : spec.query
        // Axum's form-style query decoder treats '+' as a space. URLComponents
        // leaves it literal, so escape it after encoding (without double-encoding '%').
        if let query = components.percentEncodedQuery, query.contains("+") {
            components.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw APIError.invalidBaseURL(configuration.baseURL) }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let contentType = spec.contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let userAgent = configuration.userAgent {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let appVersion = configuration.appVersion {
            request.setValue(appVersion, forHTTPHeaderField: "X-App-Version")
        }
        for (field, value) in spec.headers { request.setValue(value, forHTTPHeaderField: field) }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpMethod = spec.method.rawValue
        request.httpBody = spec.body
        request.timeoutInterval =
            spec.interactivePage
            ? min(configuration.requestTimeout, 15) : configuration.requestTimeout
        return request
    }

    private func fetchMe(token: String) async throws -> MeResponse {
        let generation = sessionGeneration
        let spec = HTTPRequestSpec(
            method: .get, path: ["users", "me"], requiresAuth: false, allowsTokenRefresh: false)
        let (data, status, _) = try await execute(spec, token: token)
        try checkSession(generation)
        if status == 401 { throw APIError.invalidToken }
        guard (200..<300).contains(status) else {
            throw APIError.invalidResponse(statusCode: status)
        }
        return try decode(MeResponse.self, from: data, status: status, spec: spec)
    }

    private func decode<Response: Decodable>(
        _ type: Response.Type, from data: Data, status: Int, spec: HTTPRequestSpec
    ) throws -> Response {
        do { return try JSONCoding.decoder.decode(type, from: data) } catch {
            onHTTPEvent?(
                "\(spec.method.rawValue) \(spec.diagnosticRoute) outcome=decode_failure status=\(status)"
            )
            throw APIError.decoding(
                statusCode: status, description: JSONCoding.decodingDescription(error))
        }
    }

    private func decodeAuthToken(_ data: Data, status: Int, spec: HTTPRequestSpec) throws -> String
    {
        let token = try decode(AuthTokenResponse.self, from: data, status: status, spec: spec).token
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw APIError.invalidToken }
        return token
    }

    private func refreshedToken() async throws -> String {
        let generation = sessionGeneration
        let task: Task<String, any Error>
        let ownsTask: Bool
        if let refreshTask {
            task = refreshTask
            ownsTask = false
        } else {
            task = Task { [self] in try await performRefresh(generation: generation) }
            refreshTask = task
            ownsTask = true
        }
        defer {
            if ownsTask, generation == sessionGeneration { refreshTask = nil }
        }
        do {
            let refreshed = try await task.value
            try checkSession(generation)
            return refreshed
        } catch {
            try checkSession(generation)
            throw error
        }
    }

    private func performRefresh(generation: UUID) async throws -> String {
        try checkSession(generation)
        guard let token, let storedToken else { throw APIError.invalidToken }
        let spec = HTTPRequestSpec(
            method: .post, path: ["auth", "refresh"], requiresAuth: false, allowsTokenRefresh: false
        )
        let response = try await execute(spec, token: token)
        try checkSession(generation)
        if response.status == 401 {
            self.token = nil
            throw APIError.invalidToken
        }
        guard (200..<300).contains(response.status) else {
            throw APIError.invalidResponse(statusCode: response.status)
        }
        let refreshed = try decodeAuthToken(response.data, status: response.status, spec: spec)
        try await onRefresh?(storedToken, refreshed)
        try checkSession(generation)
        self.storedToken = refreshed
        self.token = refreshed
        return refreshed
    }
}
