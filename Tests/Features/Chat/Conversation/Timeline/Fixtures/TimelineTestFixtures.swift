import ChahuaAPI
import Foundation
import SwiftUI

@testable import chahua_apple

@MainActor
enum TimelineTestFixtures {
    #if os(macOS)
        static func environment(width: CGFloat, parent: NSViewController)
            -> TimelineLayoutEnvironment
        {
            .current(
                timelineWidth: width,
                mediaHeightLimit: TimelineLayoutEnvironment.mediaHeightLimit(
                    viewportHeight: parent.view.bounds.height),
                displayScale: parent.view.window?.backingScaleFactor ?? 2,
                bodySize: NSFont.preferredFont(forTextStyle: .body).pointSize,
                captionSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize,
                caption2Size: NSFont.preferredFont(forTextStyle: .caption2).pointSize,
                layoutDirection: parent.view.userInterfaceLayoutDirection == .rightToLeft
                    ? .rightToLeft : .leftToRight)
        }

        static func layout(
            row: TimelineRow, width: CGFloat, parent: NSViewController, cache: TimelineLayoutCache
        ) -> TimelineRowLayout {
            let environment = environment(width: width, parent: parent)
            let presentation = TimelineRowPresentation.make(
                row: row, currentUserID: 1, isThreadTimeline: false,
                environment: environment)
            return cache.layout(for: presentation, environment: environment)
        }
    #else
        static func environment(width: CGFloat, parent: UIViewController)
            -> TimelineLayoutEnvironment
        {
            let traits = parent.traitCollection
            return .current(
                timelineWidth: width, displayScale: traits.displayScale,
                bodySize: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
                    .pointSize,
                captionSize: UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
                    .pointSize,
                caption2Size: UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traits)
                    .pointSize,
                avatarSize: UIFontMetrics(forTextStyle: .body).scaledValue(
                    for: 36, compatibleWith: traits),
                layoutDirection: parent.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
                    ? .rightToLeft : .leftToRight)
        }

        static func layout(
            row: TimelineRow, width: CGFloat, parent: UIViewController, cache: TimelineLayoutCache
        ) -> TimelineRowLayout {
            let environment = environment(width: width, parent: parent)
            let presentation = TimelineRowPresentation.make(
                row: row, currentUserID: 1, isThreadTimeline: false,
                environment: environment)
            return cache.layout(for: presentation, environment: environment)
        }
    #endif

    static func pending(
        id: String, at second: Int = 0, type: MessageType = .text,
        text: String = "Queued message", phase: OutboxPhase = .queued(blockedBy: nil)
    ) -> PendingOutgoingMessage {
        PendingOutgoingMessage(
            chatID: "chat", clientGeneratedID: id,
            body: .init(messageType: type, clientGeneratedId: id, message: text),
            enqueuedAt: date(second: second), senderID: 1, phase: phase)
    }

    static func stableKey(
        _ id: String, senderID: Int32 = 1, chatID: String = "chat", threadID: String? = nil
    ) -> ConversationMessageStableKey {
        .clientGenerated(id, senderID: senderID, chatID: chatID, threadID: threadID)
    }

    static func capturedPreferenceSnapshot(firstID: UInt64, name: String) throws
        -> ForwardedRecordSnapshot
    {
        let messages = try (0..<2).map { offset in
            let message = try Self.message(
                id: firstID + UInt64(offset), chatID: name, senderID: 2, senderName: name,
                at: offset, text: "Hi")
            return ForwardedMessageResponse(
                originalMessageId: message.id, originalChatId: message.chatId,
                message: message.message, messageType: .text, sender: message.sender,
                originalCreatedAt: message.createdAt)
        }
        return ForwardedRecordSnapshot(
            response: .init(total: messages.count, messages: messages), currentUserID: 1)
    }

    /// `id` is the server message ID; ascending IDs are server (timeline) order.
    static func message(
        id: UInt64,
        chatID: String = "chat",
        senderID: Int32 = 1,
        senderName: String? = "Ada",
        at second: Int,
        dayOffset: Int = 0,
        hour: Int = 0,
        minute: Int = 0,
        type: MessageType = .text,
        text: String? = nil,
        isDeleted: Bool = false,
        clientGeneratedID: String? = nil,
        fields: [String: Any] = [:]
    ) throws -> MessageResponse {
        let data = Data(
            """
            {
              "id": "\(id)", "chatId": "\(chatID)", "clientGeneratedId": "\(clientGeneratedID ?? "client-\(id)")", "messageType": "\(type.rawValue)",
              "sender": {"uid": \(senderID), "gender": 0, "name": \(jsonString(senderName)), "avatarUrl": null, "userGroup": null},
              "createdAt": "2026-09-\(String(format: "%02d", 1 + dayOffset))T\(String(format: "%02d", hour)):\(String(format: "%02d", minute)):\(String(format: "%02d", second))Z", "isEdited": false, "isDeleted": \(isDeleted),
              "hasAttachments": false, "attachments": [], "reactions": [], "mentions": [], "message": \(jsonString(text ?? "message \(id)"))
            }
            """.utf8)
        guard !fields.isEmpty else { return try decoder.decode(MessageResponse.self, from: data) }
        var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        object.merge(fields) { _, new in new }
        return try decoder.decode(
            MessageResponse.self, from: JSONSerialization.data(withJSONObject: object))
    }

    static func page(
        _ messages: [MessageResponse],
        olderCursor: MessageID? = nil,
        newerCursor: MessageID? = nil
    ) throws -> ListMessagesResponse {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let messagesJSON = try String(decoding: encoder.encode(messages), as: UTF8.self)
        return try decoder.decode(
            ListMessagesResponse.self,
            from: Data(
                "{\"messages\":\(messagesJSON),\"olderCursor\":\(jsonString(olderCursor?.description)),\"newerCursor\":\(jsonString(newerCursor?.description))}"
                    .utf8)
        )
    }

    static func date(dayOffset: Int = 0, second: Int) -> Date {
        Calendar(identifier: .gregorian).date(
            byAdding: .day, value: dayOffset, to: Date(timeIntervalSince1970: 1_788_220_800))!
            .addingTimeInterval(TimeInterval(second))
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static func jsonString(_ value: String?) -> String {
        guard let value else { return "null" }
        return "\"\(value)\""
    }
}
