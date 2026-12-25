import ChahuaAPI
import Foundation
import os

/// Process-local diagnostics. Callers must supply only fixed labels and sanitized metadata.
nonisolated final class AppDiagnostics: Sendable {
    enum Category: String, Sendable {
        case app, http, realtime, storage, timeline
    }

    static let shared = AppDiagnostics()
    private static let timestampStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private struct Entry: Sendable {
        let instant: ContinuousClock.Instant
        var line: String
    }

    private struct Buffer: Sendable {
        var entries: ArraySlice<Entry> = []
        var byteCount = 0

        mutating func trim(before oldest: ContinuousClock.Instant, to limit: Int) {
            while let first = entries.first, first.instant < oldest || byteCount > limit {
                byteCount -= first.line.utf8.count
                // A slice retains its backing allocation, including elements outside its range.
                entries[entries.startIndex].line = ""
                entries.removeFirst()
            }
            if entries.isEmpty {
                entries = []
            } else if entries.startIndex >= 64, entries.startIndex >= entries.count {
                entries = ArraySlice(Array(entries))
            }
        }
    }

    private let maxAge: Duration
    private let maxBytes: Int
    private let buffer = OSAllocatedUnfairLock(initialState: Buffer())

    init(maxAge: Duration = .seconds(15 * 60), maxBytes: Int = 2 * 1024 * 1024) {
        self.maxAge = maxAge
        self.maxBytes = maxBytes
    }

    func record(_ category: Category, _ detail: String, at instant: ContinuousClock.Instant? = nil)
    {
        buffer.withLock { buffer in
            let now = instant ?? .now
            let line =
                "\(Date.now.formatted(Self.timestampStyle)) [\(category.rawValue)] \(detail)\n"
            let bytes = line.utf8.count
            // Do not discard useful history if a single event cannot fit.
            if bytes <= maxBytes {
                buffer.entries.append(Entry(instant: now, line: line))
                buffer.byteCount += bytes
            }
            buffer.trim(before: now - maxAge, to: maxBytes)
        }
    }

    func snapshot(prefix: String = "", at instant: ContinuousClock.Instant? = nil) -> Data {
        buffer.withLock { buffer in
            buffer.trim(before: (instant ?? .now) - maxAge, to: maxBytes)
            var data = Data(capacity: prefix.utf8.count + buffer.byteCount)
            data.append(contentsOf: prefix.utf8)
            for entry in buffer.entries { data.append(contentsOf: entry.line.utf8) }
            return data
        }
    }

    func jsonReport(version: String, build: String, platform: String, at date: Date = .now) throws
        -> Data
    {
        struct Report: Encodable {
            let generatedAt: String
            let version: String
            let build: String
            let platform: String
            let events: [String]
        }
        let events = buffer.withLock { buffer in
            buffer.trim(before: .now - maxAge, to: maxBytes)
            return buffer.entries.map { String($0.line.dropLast()) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(
            Report(
                generatedAt: date.formatted(Self.timestampStyle),
                version: version, build: build, platform: platform, events: events))
    }

    static func failure(_ error: Error) -> String {
        switch error {
        case is CancellationError: "cancelled"
        case APIError.http(let status, _), APIError.retryableHTTP(let status, _, _),
            APIError.invalidResponse(let status):
            "status=\(status)"
        case APIError.transport(let cause): "transport=\(cause.code.rawValue)"
        case APIError.decoding(let status, _): "decoding status=\(status)"
        case APIError.invalidToken: "invalidToken"
        default: "failed"
        }
    }

    func clear() {
        buffer.withLock { $0 = Buffer() }
    }

    // Swift's process-randomized hash keeps references comparable within a report without
    // exporting actual conversation, thread, or message IDs.
    static func scope(chatID: String, threadID: String?) -> String {
        "chat=\(reference(chatID)) thread=\(reference(threadID))"
    }

    static func message(_ id: MessageID?) -> String {
        reference(id?.description)
    }

    private static func reference(_ id: String?) -> String {
        id.map { String(UInt(bitPattern: $0.hashValue), radix: 16) } ?? "-"
    }
}
