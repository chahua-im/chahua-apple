import Foundation
import XCTest

@testable import ChahuaAPI

final class RealtimeModelTests: XCTestCase {
    private let largeID = "9007199254740993"
    /// Above 2^53: exact only if the wire string is parsed as an integer, not a Double.
    private let largeMessageID = MessageID(9_007_199_254_740_993)
    private let timestamp = "2026-09-01T12:34:56.123Z"

    func testThreadBrowseKeepsOpaqueCursorAndLatestReply() throws {
        var root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(messageJSON.utf8)) as? [String: Any])
        var reply = root
        reply["id"] = "9007199254740994"
        reply["message"] = "last visible"
        root["threadInfo"] =
            [
                "replyCount": 4, "lastReply": reply,
                "activity": ["lastReplyAt": timestamp, "activeUntil": "2026-09-01T12:44:56Z"],
            ] as [String: Any]
        let wire: [String: Any] = ["threads": [root], "nextCursor": "4:9007199254740993"]
        let page = try JSONCoding.decoder.decode(
            ListChatThreadsResponse.self,
            from: JSONSerialization.data(withJSONObject: wire))
        let info = try XCTUnwrap(page.threads.first?.threadInfo)
        XCTAssertEqual(info.lastReply?.message, "last visible")
        XCTAssertEqual(info.activity?.lastReplyAt, info.lastReply?.createdAt)
        let query = ListChatThreadsQuery(
            cursor: page.nextCursor, order: .mostReplies, includeLastReply: true)
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: query.queryItems.map { ($0.name, $0.value ?? "") }),
            ["cursor": "4:9007199254740993", "order": "mostReplies", "includeLastReply": "true"])
    }

    func testAttachmentStateDefaultsAndAlwaysEncodesWithoutBoolAlias() throws {
        let value = AttachmentResponse(
            id: "media", url: "https://media.example/original", kind: "image", size: 123,
            fileName: "original.png", width: 320, height: 240)
        var wire = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        XCTAssertEqual(value.state, .available)
        XCTAssertEqual(wire["state"] as? String, "available")
        XCTAssertNil(wire["unavailable"])
        wire.removeValue(forKey: "state")
        XCTAssertEqual(
            try JSONDecoder().decode(
                AttachmentResponse.self, from: JSONSerialization.data(withJSONObject: wire)),
            value)
        // The old boolean is not a wire alias; only the local database migrates it.
        for flag in [false, true] {
            wire["unavailable"] = flag
            let decoded = try JSONDecoder().decode(
                AttachmentResponse.self, from: JSONSerialization.data(withJSONObject: wire))
            XCTAssertEqual(decoded.state, .available)
        }
        for state in [AttachmentState.available, .unavailable] {
            wire["state"] = state.rawValue
            let decoded = try JSONDecoder().decode(
                AttachmentResponse.self, from: JSONSerialization.data(withJSONObject: wire))
            XCTAssertEqual(decoded.state, state)
            let encoded = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
            XCTAssertEqual(encoded["state"] as? String, state.rawValue)
            XCTAssertNil(encoded["unavailable"])
            XCTAssertEqual(
                try JSONDecoder().decode(
                    AttachmentResponse.self, from: JSONEncoder().encode(decoded)), decoded)
        }
        for invalid in ["expired", "", false, true, 0, NSNull()] as [Any] {
            wire["state"] = invalid
            XCTAssertThrowsError(
                try JSONDecoder().decode(
                    AttachmentResponse.self, from: JSONSerialization.data(withJSONObject: wire)))
        }
    }

    func testCompactAttachmentsAcceptOptionalFileNameWithoutAvailability() throws {
        let named = try JSONDecoder().decode(
            MessagePreviewAttachment.self,
            from: Data(#"{"kind":"application/pdf","fileName":"a.pdf"}"#.utf8))
        XCTAssertEqual(named.fileName, "a.pdf")
        let compact = MessagePreviewAttachment(kind: "image")
        let wire = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(compact)) as? [String: String])
        XCTAssertEqual(wire, ["kind": "image"])
        for extra in [#""unavailable":true"#, #""state":"unavailable""#, #""state":false"#] {
            XCTAssertEqual(
                try JSONDecoder().decode(
                    MessagePreviewAttachment.self,
                    from: Data("{\"kind\":\"image\",\(extra)}".utf8)),
                compact)
        }
    }

    func testStickerCaptionsSurviveSavedAndForwardedPreviews() throws {
        let sender = User(uid: 2, gender: 0, name: "Captured", avatarUrl: nil, userGroup: nil)
        let date = Date(timeIntervalSince1970: 1)
        let labels = MessagePreviewRenderer.Labels(
            attachment: "file", deleted: "deleted", image: "image",
            invite: "invite", sticker: "[Sticker]", video: "video", voiceMessage: "voice")
        for (emoji, name, expected) in [
            ("", "", "[Sticker]"), ("", "茶", "[Sticker] 茶"),
            ("🍵", "", "[Sticker] 🍵"), ("🍵", "茶", "[Sticker] 🍵 茶"),
        ] {
            let saved = SavedMessageResponse(
                id: "saved", originalMessageId: MessageID(7), originalChatId: "source",
                originalSenderUid: sender.uid, originalCreatedAt: date, savedAt: date,
                messageType: .sticker,
                sender: sender,
                chat: SavedChatSnapshot(id: "source", name: "Captured chat", avatarUrl: nil),
                sticker: SavedStickerSnapshot(
                    id: "s", emoji: emoji, name: name, mediaUrl: "https://media.example/s",
                    mediaContentType: "image/png"), canLocateContext: false)
            let forwarded = try JSONDecoder().decode(
                ForwardedMessageResponse.self,
                from: JSONEncoder().encode(saved.capturedRecord))
            let preview = forwarded.timelineMessage.replyPreview
            XCTAssertEqual(MessagePreviewRenderer.render(preview, labels: labels), expected)
            XCTAssertEqual(
                MessagePreviewRenderer.render(preview.redactedForDeletion(), labels: labels),
                "deleted")
        }
    }

    func testOnlySingleFileReplyCarriesNameAndInternalForwardOmitsIt() {
        let file = AttachmentResponse(
            id: "f", url: "https://media.example/image", kind: "image/png",
            size: 12, fileName: "original.png")
        let message = MessageResponse(
            id: MessageID(8), chatId: "chat", clientGeneratedId: "client",
            messageType: .file,
            sender: User(uid: 1, gender: 0, name: nil, avatarUrl: nil, userGroup: nil),
            createdAt: .distantPast, hasAttachments: true, attachments: [file])
        XCTAssertEqual(message.replyPreview.attachments.first?.fileName, "original.png")
        XCTAssertNil(message.compactForwardPreview.attachments.first?.fileName)
        XCTAssertTrue(
            message.replacingAttachments([file, file]).replyPreview.attachments.allSatisfy {
                $0.fileName == nil
            })
        XCTAssertTrue(message.redactedForDeletion().replyPreview.attachments.isEmpty)
    }

    func testUnavailableAttachmentsSurviveSavedAndForwardedSnapshotConversions() throws {
        let sender = User(uid: 2, gender: 0, name: "Captured", avatarUrl: nil, userGroup: nil)
        let date = Date(timeIntervalSince1970: 1)
        let unavailable = AttachmentResponse(
            id: "unavailable", url: "https://media.example/original", kind: "image", size: 123,
            fileName: "original.png", width: 320, height: 240, state: .unavailable)
        let available = AttachmentResponse(
            id: "available", url: "https://media.example/other", kind: "file", size: 456,
            fileName: "other.pdf")
        let saved = SavedMessageResponse(
            id: "saved", originalMessageId: MessageID(7), originalChatId: "source",
            originalSenderUid: sender.uid, originalCreatedAt: date, savedAt: date,
            messageType: .text, attachments: [available, unavailable], sender: sender,
            chat: SavedChatSnapshot(id: "source", name: "Captured chat", avatarUrl: nil),
            canLocateContext: false)
        let decoded = try JSONDecoder().decode(
            SavedMessageResponse.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(decoded, saved)
        let savedWire = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        let attachmentWire = try XCTUnwrap(savedWire["attachments"] as? [[String: Any]])
        XCTAssertEqual(attachmentWire.map { $0["state"] as? String }, ["available", "unavailable"])
        for attachment in attachmentWire {
            XCTAssertNil(attachment["externalReference"])
            XCTAssertNil(attachment["order"])
            XCTAssertNil(attachment["unavailable"])
        }
        let captured = decoded.capturedRecord
        XCTAssertEqual(decoded.attachments, [available, unavailable])
        XCTAssertEqual(captured.attachments, [available, unavailable])
        XCTAssertEqual(captured.attachments.map(\.state), [.available, .unavailable])
        let forwarded = try JSONDecoder().decode(
            ForwardedMessageResponse.self, from: JSONEncoder().encode(captured))
        XCTAssertEqual(forwarded, captured)
        XCTAssertEqual(forwarded.timelineMessage.attachments, captured.attachments)
        XCTAssertEqual(
            forwarded.timelineMessage.replyPreview.attachments,
            [
                MessagePreviewAttachment(kind: "file"),
                MessagePreviewAttachment(kind: "image"),
            ])
        let preview = ForwardedMessagePreviewResponse(
            originalMessageId: MessageID(7), originalChatId: "source", message: nil,
            messageType: .text, sender: sender, originalCreatedAt: date,
            attachments: forwarded.timelineMessage.replyPreview.attachments)
        let decodedPreview = try JSONDecoder().decode(
            ForwardedMessagePreviewResponse.self, from: JSONEncoder().encode(preview))
        XCTAssertEqual(decodedPreview.replyPreview.attachments, preview.attachments)
        let withReply = ForwardedMessageResponse(
            originalMessageId: MessageID(8), originalChatId: "source", message: "reply",
            messageType: .text, sender: sender, originalCreatedAt: date,
            reply: .internal(originalMessageId: MessageID(7), preview: decodedPreview))
        XCTAssertEqual(
            withReply.timelineMessage.replyToMessage?.attachments, preview.attachments)
        XCTAssertTrue(forwarded.timelineMessage.redactedForDeletion().attachments.isEmpty)
        XCTAssertEqual(saved.attachments, [available, unavailable])
    }

    func testForwardMetadataCacheRoundTripAndCapturedReplyProjection() throws {
        let ordinary = try JSONCoding.decoder.decode(
            MessageResponse.self, from: Data(messageJSON.utf8))
        XCTAssertNil(ordinary.forwardedFrom)
        XCTAssertNil(ordinary.forwardedPreview)
        XCTAssertNil(ordinary.systemKind)
        XCTAssertNil(ordinary.systemLinks)
        var systemWire = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(messageJSON.utf8)) as? [String: Any])
        systemWire["messageType"] = "system"
        systemWire["systemKind"] = "message_pinned"
        systemWire["systemLinks"] = ["messageId": "9223372036854775807", "uid": 17]
        let system = try JSONCoding.decoder.decode(
            MessageResponse.self, from: JSONSerialization.data(withJSONObject: systemWire))
        XCTAssertEqual(system.systemKind, .messagePinned)
        XCTAssertEqual(system.systemLinks?.messageId, MessageID(UInt64(Int64.max)))
        XCTAssertEqual(system.replyPreview.systemLinks, system.systemLinks)
        XCTAssertEqual(system.replyPreview.systemKind, system.systemKind)
        XCTAssertNil(system.redactedForDeletion().systemLinks)
        XCTAssertNil(system.replyPreview.redactedForDeletion().systemLinks)
        XCTAssertEqual(
            try JSONCoding.decoder.decode(
                MessageResponse.self, from: JSONCoding.encoder.encode(system)), system)
        XCTAssertTrue(SystemMessageKind.memberAdded.isMembership)
        XCTAssertFalse(SystemMessageKind.messagePinned.isMembership)
        let original = User(
            uid: 2, gender: 0, name: "Captured sender", avatarUrl: nil, userGroup: nil)
        let captured = ForwardedMessagePreviewResponse(
            originalMessageId: MessageID(7), originalChatId: "source", message: "pendingAudio",
            messageType: .placeholder, sender: original, originalCreatedAt: ordinary.createdAt)
        let preview = ForwardedMessagesPreviewResponse(
            total: 2, containsForwardedMessages: false, messages: [captured])
        let forwarded = MessageResponse(
            id: ordinary.id, chatId: ordinary.chatId, clientGeneratedId: ordinary.clientGeneratedId,
            messageType: .text, sender: ordinary.sender, createdAt: ordinary.createdAt,
            message: "immutable",
            forwardedFrom: ForwardedFromInfo(
                sender: original, originalChatId: "source", originalMessageId: MessageID(7)),
            forwardedBundleId: "bundle", forwardedPreview: preview)
        let decoded = try JSONDecoder().decode(
            MessageResponse.self, from: JSONEncoder().encode(forwarded))
        XCTAssertEqual(decoded, forwarded)
        XCTAssertEqual(decoded.replyPreview.id, ordinary.id)
        XCTAssertEqual(decoded.replyPreview.forwardedFromName, "Captured sender")
        XCTAssertEqual(decoded.replacingMessageText("changed"), decoded)
        let item = ForwardedMessageResponse(
            originalMessageId: MessageID(8), originalChatId: "source", message: "reply",
            messageType: .text, sender: original, originalCreatedAt: ordinary.createdAt,
            reply: .internal(originalMessageId: captured.originalMessageId, preview: captured))
        XCTAssertEqual(item.timelineMessage.replyToMessage?.id, captured.originalMessageId)
        XCTAssertEqual(item.timelineMessage.replyToMessage?.messageType, .placeholder)
        let redacted = ForwardedMessageResponse(
            originalMessageId: MessageID(9), originalChatId: "source", message: "reply",
            messageType: .text, sender: original, originalCreatedAt: ordinary.createdAt,
            reply: .redacted)
        XCTAssertNil(redacted.timelineMessage.replyToMessage)
        let roundTrip = try JSONCoding.decoder.decode(
            ForwardedMessageResponse.self, from: JSONCoding.encoder.encode(item))
        XCTAssertEqual(roundTrip, item)
        let labels = MessagePreviewRenderer.Labels(
            attachment: "file", deleted: "deleted", image: "image", invite: "invite",
            sticker: "sticker", video: "video", voiceMessage: "voice",
            forwarded: "records", pendingAudio: "pending voice", nestedForward: "nested records")
        XCTAssertEqual(
            MessagePreviewRenderer.render(captured.replyPreview, labels: labels), "pending voice")
        XCTAssertEqual(
            MessagePreviewRenderer.render(ordinary.replyPreview, labels: labels), "original")
        XCTAssertEqual(
            MessagePreviewRenderer.render(
                ordinary.replacingMessageText("pendingAudio").replyPreview, labels: labels),
            "pendingAudio", "Only placeholder-typed values interpret reason codes")
    }

    func testConversationWatchesDecodeAbsoluteSnapshotsAndPartialUpdates() throws {
        guard
            case .conversationUnread(let summary) = try event(
                "conversationUnread",
                #"{"requestId":4294967295,"full":true,"appBadgeCount":12,"mainUnread":{"showUnreadMessageCount":true,"chats":[{"chatId":"9007199254740993","unreadCount":1000},{"chatId":"9223372036854775807","unreadCount":12}]},"summaries":[{"key":"groups","unreadMessageCount":19,"unreadUnmutedMessageCount":11,"unreadConversationCount":3,"unreadUnmutedConversationCount":2,"unreadAttentionCount":7,"unreadUnmutedAttentionCount":5}]}"#
            )
        else { return XCTFail("Expected unread snapshot") }
        XCTAssertEqual(summary.requestId, UInt32.max)
        XCTAssertTrue(summary.full)
        XCTAssertEqual(summary.appBadgeCount, 12)
        XCTAssertEqual(
            summary.mainUnread,
            .init(
                showUnreadMessageCount: true,
                chats: [
                    .init(chatId: "9007199254740993", unreadCount: 1000),
                    .init(chatId: "9223372036854775807", unreadCount: 12),
                ]))
        XCTAssertEqual(
            summary.summaries,
            [
                .init(
                    key: "groups", unreadAttentionCount: 7, unreadConversationCount: 3,
                    unreadMessageCount: 19, unreadUnmutedAttentionCount: 5,
                    unreadUnmutedConversationCount: 2, unreadUnmutedMessageCount: 11)
            ])
        guard
            case .conversationUnread(let partial) = try event(
                "conversationUnread", #"{"requestId":0,"full":false,"summaries":[]}"#
            )
        else { return XCTFail("Expected unread partial") }
        XCTAssertFalse(partial.full)
        XCTAssertNil(partial.appBadgeCount)
        XCTAssertNil(partial.mainUnread)
        for full in [false, true] {
            guard
                case .conversationUnread(let empty) = try event(
                    "conversationUnread",
                    "{\"requestId\":1,\"full\":\(full),\"summaries\":[],\"mainUnread\":{\"showUnreadMessageCount\":false,\"chats\":[]}}"
                )
            else { return XCTFail("Expected empty Main snapshot") }
            XCTAssertEqual(empty.mainUnread, .init(showUnreadMessageCount: false, chats: []))
            guard
                case .conversationUnread(let omitted) = try event(
                    "conversationUnread",
                    "{\"requestId\":1,\"full\":\(full),\"summaries\":[]}")
            else { return XCTFail("Expected omitted Main snapshot") }
            XCTAssertNil(omitted.mainUnread)
        }
        XCTAssertNil(
            ConversationUnreadPayload(requestId: 1, full: true, summaries: []).mainUnread)
        guard
            case .conversationStates(let states) = try event(
                "conversationStates",
                #"{"requestId":7,"full":false,"states":[{"chatId":"9223372036854775807","threadId":"9007199254740993","accessible":true,"lastReadMessageId":"9007199254740993","unreadCount":4,"unreadMentions":2,"unreadReactions":1},{"chatId":"42","threadId":null,"accessible":false,"lastReadMessageId":null,"unreadCount":0,"unreadMentions":0,"unreadReactions":0}]}"#
            )
        else { return XCTFail("Expected states") }
        XCTAssertEqual(states.requestId, 7)
        XCTAssertFalse(states.full)
        XCTAssertEqual(
            states.states[0],
            .init(
                chatId: "9223372036854775807", threadId: largeMessageID, accessible: true,
                lastReadMessageId: largeMessageID, unreadCount: 4, unreadMentions: 2,
                unreadReactions: 1))
        XCTAssertFalse(states.states[1].accessible)
        XCTAssertNil(states.states[1].threadId)
        XCTAssertNil(states.states[1].lastReadMessageId)
        guard
            case .conversationUnreadError(let unreadError) = try event(
                "conversationUnreadError", #"{"requestId":8}"#
            )
        else { return XCTFail("Expected unread error") }
        XCTAssertEqual(unreadError.requestId, 8)
        guard
            case .conversationStatesError(let statesError) = try event(
                "conversationStatesError", #"{"requestId":9}"#
            )
        else { return XCTFail("Expected states error") }
        XCTAssertEqual(statesError.requestId, 9)
    }

    func testMalformedConversationWatchFramesFailInsteadOfBecomingUnknown() throws {
        for (name, payload) in [
            ("conversationUnread", #"{"requestId":1,"full":true}"#),
            ("conversationUnread", #"{"requestId":4294967296,"full":true,"summaries":[]}"#),
            (
                "conversationUnread",
                #"{"requestId":1,"full":true,"summaries":[],"mainUnread":{"showUnreadMessageCount":false,"chats":[{"chatId":42,"unreadCount":1}]}}"#
            ),
            (
                "conversationUnread",
                #"{"requestId":1,"full":true,"summaries":[],"mainUnread":{"chats":[]}}"#
            ),
            (
                "conversationUnread",
                #"{"requestId":1,"full":true,"summaries":[],"mainUnread":{"showUnreadMessageCount":true,"chats":[{"chatId":"42"}]}}"#
            ),
            ("conversationUnreadError", #"{"requestId":-1}"#),
            ("conversationStatesError", "{}"),
            (
                "conversationStates",
                #"{"requestId":1,"full":true,"states":[{"chatId":"42","accessible":true,"unreadCount":0,"unreadMentions":0}]}"#
            ),
        ] {
            XCTAssertThrowsError(try event(name, payload))
        }
    }

    func testScopedReceiptsMembershipAndBulkReconciliationDecodeOptionalFields() throws {
        guard
            case .readReceiptChanged(let receipt) = try event(
                "readReceiptChanged",
                #"{"chatId":"42","readerUid":17,"threadRootId":"9007199254740993","peerLastReadMessageId":"9223372036854775807","personalRevision":"9007199254740994"}"#
            )
        else { return XCTFail("Expected scoped receipt") }
        XCTAssertEqual(receipt.readerUid, 17)
        XCTAssertEqual(receipt.threadRootId, largeMessageID)
        XCTAssertEqual(receipt.peerLastReadMessageId, MessageID(UInt64(Int64.max)))
        XCTAssertEqual(receipt.personalRevision, 9_007_199_254_740_994)
        guard
            case .threadMembershipChanged(let membership) = try event(
                "threadMembershipChanged",
                #"{"chatId":"42","threadRootId":"9","status":{"subscribed":true,"archived":false}}"#
            )
        else { return XCTFail("Expected absolute membership") }
        XCTAssertEqual(membership.status, .init(subscribed: true, archived: false))
        for complete in [false, true] {
            guard
                case .messagesBulkDeleted(let batch) = try event(
                    "messagesBulkDeleted",
                    #"{"chatId":"42","messageIds":[],"complete":\#(complete),"threadRootIds":["9007199254740993"]}"#
                )
            else { return XCTFail("Expected reconciliation batch") }
            XCTAssertEqual(batch.complete, complete)
            XCTAssertEqual(batch.threadRootIds, [largeMessageID])
        }
    }

    func testDirectedActivityNotificationsDecodeKindsAndExactScopes() throws {
        for kind in [NotificationType.mention, .reply, .reaction] {
            guard
                case .notification(let payload) = try event(
                    "notification",
                    #"{"actorUid":2,"actorName":"Ada","chatId":"42","messageId":"9007199254740993","notificationType":"\#(kind.rawValue)","threadRootId":"9"}"#
                )
            else { return XCTFail("Expected directed activity") }
            XCTAssertEqual(payload.notificationType, kind)
            XCTAssertEqual(payload.actorUid, 2)
            XCTAssertEqual(payload.actorName, "Ada")
            XCTAssertEqual(payload.chatId, "42")
            XCTAssertEqual(payload.messageId, largeMessageID)
            XCTAssertEqual(payload.threadRootId, MessageID(9))
        }
        guard
            case .notification(let mainChat) = try event(
                "notification",
                #"{"actorUid":3,"chatId":"42","messageId":"9","notificationType":"reaction"}"#
            )
        else { return XCTFail("Expected main chat activity") }
        XCTAssertNil(mainChat.threadRootId)
        XCTAssertNil(mainChat.actorName)
        XCTAssertNil(mainChat.reaction)
        for added in [false, true] {
            guard
                case .notification(let reaction) = try event(
                    "notification",
                    #"{"actorUid":3,"chatId":"42","messageId":"9","notificationType":"reaction","reaction":{"added":\#(added),"createdAt":"1970-01-01T00:00:01.125Z"}}"#
                )
            else { return XCTFail("Expected enriched reaction") }
            XCTAssertEqual(reaction.reaction?.added, added)
            XCTAssertEqual(reaction.reaction?.createdAt, Date(timeIntervalSince1970: 1.125))
        }
        XCTAssertThrowsError(
            try event(
                "notification",
                #"{"actorUid":3,"chatId":"42","messageId":"9","notificationType":"unknown"}"#))
    }

    func testReadReceiptInvalidationDistinguishesPrivacyRevocationFromProgress() throws {
        guard
            case .readReceiptChanged(let progress) = try event(
                "readReceiptChanged", #"{"chatId":"42"}"#)
        else { return XCTFail("Expected receipt progress") }
        XCTAssertEqual(progress.chatId, "42")
        XCTAssertNil(progress.privacyChanged)
        XCTAssertNil(progress.readerUid)
        XCTAssertNil(progress.threadRootId)
        XCTAssertNil(progress.peerLastReadMessageId)
        XCTAssertNil(progress.personalRevision)
        guard
            case .readReceiptChanged(let privacy) = try event(
                "readReceiptChanged", #"{"chatId":"42","privacyChanged":true}"#)
        else { return XCTFail("Expected receipt privacy revocation") }
        XCTAssertEqual(privacy.chatId, "42")
        XCTAssertEqual(privacy.privacyChanged, true)
    }

    func testPersonalReadChangesDecodeFlattenedProgressAndAbsoluteMarkedUnread() throws {
        let name = "conversationReadStateChanged"
        guard
            case .conversationReadStateChanged(let advance) = try event(
                name,
                #"{"change":{"kind":"advanced","chatId":"42","threadId":"9007199254740993","lastReadMessageId":"9223372036854775807","caughtUp":true,"personalRevision":"9007199254740994"}}"#
            ), case .advanced(let conversation, let progress) = advance.change
        else { return XCTFail("Expected read progress") }
        XCTAssertEqual(conversation, .init(chatId: "42", threadId: largeMessageID))
        XCTAssertEqual(progress.lastReadMessageId, MessageID(UInt64(Int64.max)))
        XCTAssertTrue(progress.caughtUp)
        XCTAssertEqual(progress.personalRevision, 9_007_199_254_740_994)

        guard
            case .conversationReadStateChanged(let marked) = try event(
                name,
                #"{"change":{"kind":"markedUnread","personalRevision":"9007199254740995","state":{"chatId":"42","category":"dm","archived":false,"muted":false,"lastReadMessageId":null,"reactionsReadAt":null,"unreadMessageCount":0,"hasUnreadMention":true,"hasUnreadReaction":false}}}"#
            ), case .markedUnread(let state, let revision) = marked.change
        else { return XCTFail("Expected absolute marked-unread state") }
        XCTAssertEqual(state.conversation, .init(chatId: "42"))
        XCTAssertTrue(state.hasUnreadMention)
        XCTAssertNil(state.lastReadMessageId)
        XCTAssertEqual(revision, 9_007_199_254_740_995)

        guard
            case .conversationReadStateChanged(let reactions) = try event(
                name,
                #"{"change":{"kind":"reactionsRead","chatId":"42","threadId":"9007199254740993","reactionsReadAt":"1970-01-01T00:00:01.125Z","hasUnreadReaction":true,"personalRevision":"9007199254740996"}}"#
            ),
            case .reactionsRead(let key, let date, let hasUnreadReaction, let reactionRevision) =
                reactions.change
        else { return XCTFail("Expected reaction progress") }
        XCTAssertEqual(key, conversation)
        XCTAssertEqual(date, Date(timeIntervalSince1970: 1.125))
        XCTAssertTrue(hasUnreadReaction)
        XCTAssertEqual(reactionRevision, 9_007_199_254_740_996)
    }

    func testUnreadSyncRejectsMalformedKnownFrames() throws {
        XCTAssertThrowsError(try event("unreadSyncHello", #"{"version":"1"}"#))
        XCTAssertThrowsError(
            try event(
                "conversationReadStateChanged",
                #"{"change":{"kind":"advanced","chatId":"42","caughtUp":true,"personalRevision":"3"}}"#
            ))
        XCTAssertThrowsError(
            try event(
                "readReceiptChanged",
                #"{"chatId":"42","peerLastReadMessageId":"9","personalRevision":9007199254740993}"#)
        )
    }

    func testMessageVariantsPreserveOpaqueIDsAndOptionalContext() throws {
        guard case .message(let created) = try event("message", messageJSON) else {
            return XCTFail("Expected message")
        }
        XCTAssertEqual(created.id, largeMessageID)
        XCTAssertEqual(created.mentions, [])
        XCTAssertNil(created.replyRootId)
        XCTAssertNil(created.replyToMessage)
        XCTAssertNil(created.sticker)
        guard case .messageUpdated(let updated) = try event("messageUpdated", messageJSON) else {
            return XCTFail("Expected update")
        }
        XCTAssertEqual(updated.message, "original")
        guard
            case .messageDeleted(let deleted) = try event(
                "messageDeleted",
                messageJSON.replacingOccurrences(
                    of: "\"isDeleted\":false", with: "\"isDeleted\":true"))
        else { return XCTFail("Expected delete") }
        XCTAssertTrue(deleted.isDeleted)
    }

    func testMutationAndPresencePayloads() throws {
        guard
            case .messagesBulkDeleted(let bulk) = try event(
                "messagesBulkDeleted", #"{"chatId":"42","messageIds":["9007199254740993","9"]}"#)
        else { return XCTFail("Expected bulk delete") }
        XCTAssertEqual(bulk.chatId, "42")
        XCTAssertEqual(bulk.messageIds, [largeMessageID, MessageID(9)])
        XCTAssertNil(bulk.complete)
        XCTAssertNil(bulk.threadRootIds)
        guard
            case .reactionUpdated(let reaction) = try event(
                "reactionUpdated",
                #"{"messageId":"9007199254740993","chatId":"42","reactions":[{"emoji":"like","count":7,"reactors":[{"uid":2}]}]}"#
            )
        else { return XCTFail("Expected reactions") }
        XCTAssertEqual(reaction.messageId, largeMessageID)
        XCTAssertEqual(reaction.reactions[0].count, 7)
        XCTAssertNil(reaction.reactions[0].reactedByMe)
        guard
            case .threadUpdate(let thread) = try event(
                "threadUpdate",
                "{\"threadRootId\":\"\(largeID)\",\"chatId\":\"42\",\"lastReplyAt\":\"\(timestamp)\",\"replyCount\":12}"
            )
        else { return XCTFail("Expected thread") }
        XCTAssertEqual(thread.threadRootId, largeID)
        XCTAssertEqual(thread.replyCount, 12)
        XCTAssertEqual(
            thread.lastReplyAt,
            try JSONCoding.decoder.decode(Date.self, from: Data("\"\(timestamp)\"".utf8)))
        guard
            case .threadMembershipChanged(let membership) = try event(
                "threadMembershipChanged", #"{"threadRootId":"9","chatId":"42"}"#)
        else { return XCTFail("Expected membership") }
        XCTAssertEqual(membership.threadRootId, "9")
        XCTAssertNil(membership.status)
        guard
            case .chatArchiveStateChanged(let archive) = try event(
                "chatArchiveStateChanged", #"{"chatId":"42","archived":false}"#)
        else { return XCTFail("Expected archive") }
        XCTAssertFalse(archive.archived)
        XCTAssertNil(archive.mutedUntil)
        guard
            case .presenceUpdate(let presence) = try event(
                "presenceUpdate", #"{"activeConnections":3}"#)
        else { return XCTFail("Expected presence") }
        XCTAssertEqual(presence.activeConnections, 3)
    }

    func testPinEventsDecodeChatAndThreadScopes() throws {
        let pin =
            "{\"id\":\"7\",\"chatId\":\"42\",\"message\":\(messageJSON),\"pinnedBy\":2,\"pinnedAt\":\"\(timestamp)\"}"
        guard
            case .pinAdded(let added) = try event(
                "pinAdded",
                "{\"chatId\":\"42\",\"pinId\":\"7\",\"messageId\":\"\(largeID)\",\"pin\":\(pin)}")
        else { return XCTFail("Expected pin added") }
        XCTAssertEqual(added.pin?.message.id, largeMessageID)
        XCTAssertEqual(added.pin?.pinnedBy, 2)
        XCTAssertNil(added.pin?.expiresAt)
        XCTAssertNil(added.threadRootId)
        guard
            case .threadPinAdded(let threadAdded) = try event(
                "threadPinAdded",
                "{\"chatId\":\"42\",\"pinId\":\"7\",\"messageId\":\"\(largeID)\",\"threadRootId\":\"9\",\"pin\":\(pin)}"
            )
        else { return XCTFail("Expected thread pin added") }
        XCTAssertEqual(threadAdded.threadRootId, "9")
        guard
            case .pinRemoved(let removed) = try event(
                "pinRemoved", #"{"chatId":"42","pinId":"7","messageId":"9007199254740993"}"#)
        else { return XCTFail("Expected pin removed") }
        XCTAssertEqual(removed.pinId, "7")
        XCTAssertNil(removed.pin)
        guard
            case .threadPinRemoved(let threadRemoved) = try event(
                "threadPinRemoved",
                #"{"chatId":"42","pinId":"7","messageId":"9007199254740993","threadRootId":"9","pin":null}"#
            )
        else { return XCTFail("Expected thread pin removed") }
        XCTAssertEqual(threadRemoved.threadRootId, "9")
        XCTAssertNil(threadRemoved.pin)
    }

    func testPrivatePackChangeAndSubscriptionEvents() throws {
        guard
            case .stickerPackChanged(let change) = try event(
                "stickerPackChanged",
                #"{"packId":"9007199254740993","visibility":"private","deleted":true,"deletedAt":"2026-09-01T00:00:00Z","updatedAt":"2026-09-01T00:00:00Z","name":"Tea","description":null,"stickerCount":0,"previewStickers":[],"contentChanged":false}"#
            )
        else { return XCTFail("Expected a sticker pack change") }
        XCTAssertEqual(change.packId, largeID)
        XCTAssertEqual(change.visibility, .private)
        XCTAssertEqual(change.deletedAt, change.updatedAt)
        guard
            case .stickerPackOrderUpdated(let update) = try event(
                "stickerPackOrderUpdated",
                #"{"order":[],"subscription":{"packId":"9007199254740993","isSubscribed":false}}"#)
        else { return XCTFail("Expected an unsubscribe event") }
        XCTAssertEqual(update.subscription?.packId, largeID)
        XCTAssertEqual(update.subscription?.isSubscribed, false)
    }

    func testStickerFriendAndControlEvents() throws {
        guard
            case .stickerPackOrderUpdated(let order) = try event(
                "stickerPackOrderUpdated",
                #"{"order":[{"stickerPackId":"9007199254740993","lastUsedOn":1725194096}]}"#)
        else { return XCTFail("Expected sticker order") }
        XCTAssertEqual(order.order[0].stickerPackId, largeID)
        XCTAssertEqual(order.order[0].lastUsedOn, 1_725_194_096)
        guard
            case .friendRequestReceived(let received) = try event(
                "friendRequestReceived", #"{"fromUid":17}"#)
        else { return XCTFail("Expected friend request") }
        XCTAssertEqual(received.fromUid, 17)
        for status in [FriendRequestStatus.pending, .archived, .accepted, .rejected] {
            guard
                case .friendRequestResolved(let resolved) = try event(
                    "friendRequestResolved",
                    "{\"requestId\":\"\(largeID)\",\"status\":\"\(status.rawValue)\",\"byUid\":18}")
            else { return XCTFail("Expected resolution") }
            XCTAssertEqual(resolved.requestId, largeID)
            XCTAssertEqual(resolved.status, status)
            XCTAssertEqual(resolved.byUid, 18)
        }
        guard
            case .friendshipRemoved(let removed) = try event(
                "friendshipRemoved", #"{"actorUid":19}"#)
        else { return XCTFail("Expected friendship removed") }
        XCTAssertEqual(removed.actorUid, 19)
        guard
            case .groupSpeakingModeChanged(let groupMode) = try event(
                "groupSpeakingModeChanged",
                #"{"chatId":"9007199254740993","speakingMode":"threadsOnly"}"#)
        else { return XCTFail("Expected group speaking mode") }
        XCTAssertEqual(groupMode.chatId, largeID)
        XCTAssertEqual(groupMode.speakingMode, .threadsOnly)
        guard
            case .memberSpeakingModeChanged(let memberMode) = try event(
                "memberSpeakingModeChanged",
                #"{"chatId":"9007199254740993","uid":17,"role":"member","speakingMode":"repliesOnly","groupSpeakingMode":"threadsOnly","effectiveSpeakingMode":"repliesOnly"}"#
            )
        else { return XCTFail("Expected member speaking mode") }
        XCTAssertEqual(memberMode.uid, 17)
        XCTAssertEqual(memberMode.effectiveSpeakingMode, .repliesOnly)
        guard
            case .inviteJoinRequestsChanged(let requestChatID) = try event(
                "inviteJoinRequestsChanged", #"{"chatId":"9007199254740993"}"#)
        else { return XCTFail("Expected join request invalidation") }
        XCTAssertEqual(requestChatID, largeID)
        guard
            case .chatMembershipChanged(let membership) = try event(
                "chatMembershipChanged", #"{"chatId":"9007199254740993"}"#)
        else { return XCTFail("Expected chat membership change") }
        XCTAssertEqual(membership.chatId, largeID)
        guard
            case .membershipMessagePolicyChanged(let policy) = try event(
                "membershipMessagePolicyChanged", #"{"chatId":"9007199254740993"}"#)
        else { return XCTFail("Expected membership policy invalidation") }
        XCTAssertEqual(policy.chatId, largeID)
        guard
            case .chatSettingsChanged(let settings) = try event(
                "chatSettingsChanged",
                #"{"showMembershipMessages":false,"showUnreadMessageCount":true}"#)
        else { return XCTFail("Expected account chat settings") }
        XCTAssertEqual(settings, .init(showMembershipMessages: false, showUnreadMessageCount: true))
        guard case .pong = try decode(#"{"type":"pong"}"#) else { return XCTFail("Expected pong") }
        guard case .unknown(let type) = try decode(#"{"type":"futureFeature","payload":42}"#) else {
            return XCTFail("Expected unknown")
        }
        XCTAssertEqual(type, "futureFeature")
    }

    func testPresenceSnapshotDecodesCamelCaseAndExactIdentifiers() throws {
        guard
            case .presenceSnapshot(let snapshot) = try event(
                "presenceSnapshot",
                """
                {"requestId":18446744073709551615,"users":[{"uid":7,"online":true,"lastSeenAt":"\(timestamp)"},{"uid":8,"online":false,"away":true},{"uid":9,"online":false,"lastSeenAt":null,"lastSeenBucket":"withinWeek"}],"groups":[{"chatId":"\(largeID)","memberCount":4294967295,"onlineCount":2}]}
                """)
        else { return XCTFail("Expected presence snapshot") }
        XCTAssertEqual(snapshot.requestId, UInt64.max)
        XCTAssertEqual(snapshot.users.map(\.uid), [7, 8, 9])
        XCTAssertTrue(snapshot.users[0].online)
        XCTAssertEqual(
            snapshot.users[0].lastSeenAt,
            try JSONCoding.decoder.decode(Date.self, from: Data("\"\(timestamp)\"".utf8)))
        XCTAssertEqual(snapshot.users[1], UserPresenceResponse(uid: 8, online: false, away: true))
        XCTAssertNil(snapshot.users[2].lastSeenAt)
        XCTAssertEqual(snapshot.users[2].lastSeenBucket, .withinWeek)
        XCTAssertEqual(
            snapshot.groups,
            [GroupPresenceResponse(chatId: largeID, memberCount: UInt32.max, onlineCount: 2)])
    }

    func testPresenceSnapshotOptionalCorrelationDoesNotSubstituteZero() throws {
        for payload in [
            #"{"users":[],"groups":[]}"#,
            #"{"requestId":null,"users":[],"groups":[]}"#,
        ] {
            guard case .presenceSnapshot(let snapshot) = try event("presenceSnapshot", payload)
            else { return XCTFail("Expected presence snapshot") }
            XCTAssertNil(snapshot.requestId)
            XCTAssertTrue(snapshot.users.isEmpty)
            XCTAssertTrue(snapshot.groups.isEmpty)
        }
        guard
            case .presenceSnapshot(let snapshot) = try event(
                "presenceSnapshot", #"{"requestId":0,"users":[],"groups":[]}"#)
        else { return XCTFail("Expected presence snapshot") }
        XCTAssertEqual(snapshot.requestId, 0)
    }

    func testMalformedKnownPresenceSnapshotsFailRatherThanBecomingUnknown() throws {
        for payload in [
            "{}",
            #"{"users":[]}"#,
            #"{"requestId":-1,"users":[],"groups":[]}"#,
            #"{"requestId":"1","users":[],"groups":[]}"#,
            #"{"users":[{"uid":2147483648,"online":true}],"groups":[]}"#,
            #"{"users":[{"uid":7,"online":"true"}],"groups":[]}"#,
            #"{"users":[{"uid":7,"online":false,"lastSeenAt":"invalid"}],"groups":[]}"#,
            #"{"users":[],"groups":[{"chatId":42,"memberCount":2,"onlineCount":1}]}"#,
            #"{"users":[],"groups":[{"chatId":"42","memberCount":-1,"onlineCount":0}]}"#,
            #"{"users":[],"groups":[{"chatId":"42","memberCount":2,"onlineCount":4294967296}]}"#,
        ] {
            XCTAssertThrowsError(try event("presenceSnapshot", payload), payload)
        }
    }

    func testKnownMalformedEventsFailRatherThanBecomingUnknown() throws {
        XCTAssertThrowsError(try event("reactionUpdated", #"{"chatId":"42","reactions":[]}"#))
        XCTAssertThrowsError(try event("message", "{}"))
        XCTAssertThrowsError(try event("presenceUpdate", #"{"activeConnections":-1}"#))
        XCTAssertThrowsError(
            try event("friendRequestResolved", #"{"requestId":"9","status":"cancelled","byUid":1}"#)
        )
        XCTAssertThrowsError(try decode("not JSON"))
    }

    func testReactionBroadcastPreservesOnlyUnresolvedOwnershipByEmoji() throws {
        let message = try JSONCoding.decoder.decode(
            MessageResponse.self, from: Data(messageJSON.utf8))
        func summaries(_ json: String) throws -> [ReactionSummary] {
            try JSONCoding.decoder.decode([ReactionSummary].self, from: Data(json.utf8))
        }
        let previous = try summaries(
            """
            [{"emoji":"a","count":6,"reactedByMe":true},
             {"emoji":"b","count":6,"reactedByMe":false},
             {"emoji":"c","count":2,"reactedByMe":true},
             {"emoji":"gone","count":1,"reactedByMe":true}]
            """)
        let incoming = try summaries(
            """
            [{"emoji":"b","count":7},
             {"emoji":"a","count":7,"reactors":[{"uid":2},{"uid":3},{"uid":4},{"uid":5},{"uid":6}]},
             {"emoji":"c","count":1,"reactors":[{"uid":2}]},
             {"emoji":"d","count":8,"reactors":[{"uid":1}]},
             {"emoji":"e","count":9},
             {"emoji":"f","count":0}]
            """
        ).map { $0.normalizedForRealtime(currentUserID: 1) }
        let updated = message.replacingReactions(previous).applyingReactionUpdate(incoming)
        XCTAssertEqual(
            updated.reactions.map(\.reactedByMe), [false, true, false, true, nil, false])
        XCTAssertEqual(updated.reactions.map(\.emoji), incoming.map(\.emoji))
        XCTAssertEqual(updated.reactions.map(\.count), incoming.map(\.count))
        XCTAssertEqual(updated.reactions.map(\.reactors), incoming.map(\.reactors))
    }

    func testRecipientNormalizationAndRedactionCannotRestoreDeletedContent() throws {
        let reactions = try JSONCoding.decoder.decode(
            [ReactionSummary].self,
            from: Data(
                #"[{"emoji":"like","count":8,"reactedByMe":false,"reactors":[{"uid":1}]},{"emoji":"heart","count":9,"reactedByMe":true,"reactors":[{"uid":2}]}]"#
                    .utf8))
        let sticker =
            #"{"id":"s","emoji":"sticker","createdAt":"2026-09-01T00:00:00Z","isFavorited":true,"media":{"id":"media","url":"https://example.test/s","contentType":"image/png","size":10}}"#
        let content =
            messageJSON
            .replacingOccurrences(of: "\"sticker\":null", with: "\"sticker\":\(sticker)")
            .replacingOccurrences(of: "\"hasAttachments\":false", with: "\"hasAttachments\":true")
            .replacingOccurrences(
                of: "\"attachments\":[]",
                with:
                    #""attachments":[{"id":"a","url":"https://example.test/a","kind":"image","size":10,"fileName":"image.png"}],"mentions":[{"uid":2,"gender":0}]"#
            )
        let original = try JSONCoding.decoder.decode(MessageResponse.self, from: Data(content.utf8))
        let normalized = original.replacingReactions(reactions).normalizedForRealtime(
            currentUserID: 1)
        XCTAssertEqual(normalized.reactions, reactions)
        XCTAssertEqual(original.reactions, [])
        XCTAssertEqual(original.sticker?.isFavorited, true)
        XCTAssertNil(normalized.sticker?.isFavorited)
        XCTAssertEqual(normalized.replacingReactions([]).reactions, [])
        let deleted = normalized.redactedForDeletion().replacingReactions(reactions)
            .replacingThreadReplyCount(13)
        XCTAssertTrue(deleted.isDeleted)
        XCTAssertNil(deleted.message)
        XCTAssertNil(deleted.sticker)
        XCTAssertFalse(deleted.hasAttachments)
        XCTAssertEqual(deleted.attachments, [])
        XCTAssertEqual(deleted.mentions, [])
        XCTAssertEqual(deleted.reactions, [])
        XCTAssertEqual(deleted.threadInfo?.replyCount, 13)
        XCTAssertEqual(deleted.id, original.id)
        XCTAssertEqual(deleted.createdAt, original.createdAt)
    }

    func testDeletionRedactsReplyPreviewWithoutChangingIdentity() throws {
        let preview =
            #"{"id":"8","clientGeneratedId":"client-8","createdAt":"2026-09-01T12:34:56Z","sender":{"uid":1,"gender":0},"messageType":"text","attachments":[{"kind":"image"}],"mentions":[{"uid":2,"gender":0}],"isDeleted":false,"message":"quoted","sticker":{"emoji":"sticker"}}"#
        let data = messageJSON.replacingOccurrences(
            of: "\"replyToMessage\":null", with: "\"replyToMessage\":\(preview)")
        let original = try JSONCoding.decoder.decode(MessageResponse.self, from: Data(data.utf8))
        let redacted = original.redactingReplyPreview(messageIDs: [MessageID(8)])
        XCTAssertEqual(redacted.message, original.message)
        XCTAssertEqual(redacted.replyToMessage?.id, MessageID(8))
        XCTAssertEqual(redacted.replyToMessage?.sender, original.replyToMessage?.sender)
        XCTAssertEqual(redacted.replyToMessage?.createdAt, original.replyToMessage?.createdAt)
        XCTAssertEqual(redacted.replyToMessage?.isDeleted, true)
        XCTAssertNil(redacted.replyToMessage?.message)
        XCTAssertNil(redacted.replyToMessage?.sticker)
        XCTAssertEqual(redacted.replyToMessage?.attachments, [])
        XCTAssertEqual(redacted.replyToMessage?.mentions, [])
        XCTAssertEqual(original.redactingReplyPreview(messageIDs: [MessageID(9)]), original)
    }

    private var messageJSON: String {
        "{\"id\":\"\(largeID)\",\"chatId\":\"42\",\"clientGeneratedId\":\"client-1\",\"messageType\":\"text\",\"sender\":{\"uid\":1,\"gender\":0},\"createdAt\":\"\(timestamp)\",\"isEdited\":false,\"isDeleted\":false,\"hasAttachments\":false,\"attachments\":[],\"reactions\":[],\"message\":\"original\",\"replyRootId\":null,\"replyToMessage\":null,\"sticker\":null}"
    }

    private func event(_ type: String, _ payload: String) throws -> RealtimeServerEvent {
        try decode("{\"type\":\"\(type)\",\"payload\":\(payload)}")
    }

    private func decode(_ json: String) throws -> RealtimeServerEvent {
        try JSONCoding.decoder.decode(RealtimeServerEvent.self, from: Data(json.utf8))
    }
}
