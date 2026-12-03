import Foundation

/// Bounded one-shot RPCs stay separate from the legacy realtime event consumer,
/// which cannot decode JSON-RPC replies. Mutations are never automatically retried.
/// The socket owns no watches, stays inactive, and closes on completion/cancellation.
enum SessionRPC {
    static func call<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        socket: URLSessionWebSocketTask, token: String, appVersion: String?,
        method: String, params: Params, timeout: TimeInterval
    ) async throws -> Result {
        defer { socket.cancel(with: .goingAway, reason: nil) }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Result.self) { group in
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    socket.cancel(with: .goingAway, reason: nil)
                    throw APIError.transport(URLError(.timedOut))
                }
                group.addTask {
                    socket.resume()
                    try await send(
                        Request(
                            id: 1, method: "session.open",
                            params: OpenParams(token: token, appVersion: appVersion)),
                        to: socket)
                    let opened: OpenResult = try await receive(id: 1, from: socket)
                    guard opened.protocolVersion == 1, opened.authenticated else {
                        throw APIError.invalidToken
                    }
                    try await send(
                        Request<AppState>(
                            id: nil, method: "session.setAppState", params: AppState()),
                        to: socket)
                    try await send(
                        Request(
                            id: 2, method: method, params: params),
                        to: socket)
                    return try await receive(id: 2, from: socket)
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw APIError.unexpectedResponse }
                return result
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private static func send(_ request: some Encodable, to socket: URLSessionWebSocketTask)
        async throws
    {
        try Task.checkCancellation()
        let data = try JSONCoding.encoder.encode(request)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private static func receive<Result: Decodable>(id: Int, from socket: URLSessionWebSocketTask)
        async throws -> Result
    {
        while true {
            try Task.checkCancellation()
            let data: Data
            switch try await socket.receive() {
            case .string(let text): data = Data(text.utf8)
            case .data(let bytes): data = bytes
            @unknown default: throw APIError.unexpectedResponse
            }
            let header = try JSONCoding.decoder.decode(Header.self, from: data)
            guard header.jsonrpc == "2.0" else { throw APIError.unexpectedResponse }
            // Session notifications can precede the correlated response.
            guard header.id == id else {
                guard header.id == nil, header.method != nil else {
                    throw APIError.unexpectedResponse
                }
                continue
            }
            if let error = header.error {
                // Preserve structured domain data rather than the JSON-RPC envelope.
                let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let details = (envelope?["error"] as? [String: Any])?["data"]
                let body =
                    try details.map {
                        try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed])
                    } ?? data
                switch error.code {
                case 1001: throw APIError.invalidToken
                case -32602, 1000: throw APIError.http(status: 400, body: body)
                case -32601, 1004: throw APIError.http(status: 404, body: body)
                case 1009: throw APIError.http(status: 409, body: body)
                case 1010: throw APIError.http(status: 410, body: body)
                case 1013: throw APIError.http(status: 413, body: body)
                case 1003, 1103: throw APIError.http(status: 403, body: body)
                case 1429: throw APIError.http(status: 429, body: body)
                case 1503: throw APIError.unavailable
                case -32603, 1500: throw APIError.http(status: 500, body: body)
                default: throw APIError.unexpectedResponse
                }
            }
            return try JSONCoding.decoder.decode(Response<Result>.self, from: data).result
        }
    }

    private struct Request<Params: Encodable>: Encodable {
        let jsonrpc = "2.0"
        let id: Int?
        let method: String
        let params: Params
    }
    private struct OpenParams: Encodable {
        let protocolVersion = 1
        let token: String
        let appVersion: String?
    }
    private struct OpenResult: Decodable {
        let protocolVersion: Int
        let authenticated: Bool
    }
    private struct AppState: Encodable { let state = "inactive" }
    private struct Header: Decodable {
        let jsonrpc: String
        let id: Int?
        let method: String?
        let error: Failure?
    }
    private struct Failure: Decodable { let code: Int }
    private struct Response<Result: Decodable>: Decodable { let result: Result }
}
