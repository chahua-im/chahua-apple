import ChahuaAPI
import CoreGraphics
import Foundation

/// One viewer item: an image or a video attachment.
struct MessageImageItem: Identifiable, Hashable {
    let id: String
    let url: URL?
    let contentType: String
    let fileName: String
    let pixelSize: CGSize?
    let state: AttachmentState

    init(
        id: String, url: URL?, contentType: String, fileName: String, width: Int?, height: Int?,
        state: AttachmentState = .available
    ) {
        self.id = id
        self.url = url
        self.contentType = contentType
        self.fileName = fileName
        self.state = state
        if let width, let height, width > 0, height > 0 {
            pixelSize = CGSize(width: width, height: height)
        } else {
            pixelSize = nil
        }
    }

    init(_ attachment: LocalOutgoingAttachment) {
        self.init(
            id: attachment.id, url: URL(fileURLWithPath: attachment.uploadPath),
            contentType: attachment.mimeType, fileName: attachment.fileName,
            width: attachment.width, height: attachment.height)
    }

    var isVideo: Bool { contentType.lowercased().hasPrefix("video/") }
    var isImage: Bool { contentType.lowercased().hasPrefix("image/") }
}

/// One message's ordered media slots. Refreshed metadata does not change their identity or order.
struct MessageImageGallery: Identifiable {
    let id = UUID()
    let messageID: String
    private(set) var items: [MessageImageItem]
    let selectedIndex: Int
    var conversationTitle: String?
    let sentAt: Date?
    /// Captured records leave this nil: source-message changes cannot revoke a snapshot.
    var liveChatID: String?

    init?(
        messageID: String, items: [MessageImageItem], selectedID: String,
        sentAt: Date? = nil
    ) {
        let media = items.filter { $0.isImage || $0.isVideo }
        guard let selectedIndex = media.firstIndex(where: { $0.id == selectedID }),
            media[selectedIndex].state == .available
        else {
            return nil
        }
        self.messageID = messageID
        self.items = media
        self.selectedIndex = selectedIndex
        self.sentAt = sentAt
    }

    mutating func refresh(attachments: [AttachmentResponse]) {
        let metadata = Dictionary(
            attachments.lazy.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        items = items.map { item in
            guard let attachment = metadata[item.id] else {
                return MessageImageItem(
                    id: item.id, url: item.url, contentType: item.contentType,
                    fileName: item.fileName, width: item.pixelSize.map { Int($0.width) },
                    height: item.pixelSize.map { Int($0.height) }, state: .unavailable)
            }
            return MessageImageItem(
                id: attachment.id, url: URL(string: attachment.url),
                contentType: attachment.kind, fileName: attachment.fileName,
                width: attachment.width.map(Int.init), height: attachment.height.map(Int.init),
                state: attachment.state)
        }
    }

    init?(attachments: [LocalOutgoingAttachment], selectedID: String) {
        let items = attachments.compactMap { attachment in
            attachment.isFile ? nil : MessageImageItem(attachment)
        }
        self.init(messageID: selectedID, items: items, selectedID: selectedID)
    }

    init?(entry: ConversationTimelineEntry, attachmentIndex: Int) {
        let items: [MessageImageItem]
        let messageID: String
        let sentAt: Date
        guard entry.messageType == .text || entry.messageType == .file,
            entry.presentationMessage?.isDeleted != true
        else { return nil }
        if case .pending(let message) = entry {
            messageID = message.clientGeneratedID
            sentAt = message.enqueuedAt
        } else if let message = entry.presentationMessage {
            messageID = message.id.description
            sentAt = message.createdAt
        } else {
            return nil
        }
        items = entry.mediaAttachments.map {
            switch $0 {
            case .local(let attachment):
                MessageImageItem(attachment)
            case .server(let attachment):
                MessageImageItem(
                    id: attachment.id, url: URL(string: attachment.url),
                    contentType: attachment.kind, fileName: attachment.fileName,
                    width: attachment.width.map(Int.init), height: attachment.height.map(Int.init),
                    state: attachment.state)
            }
        }
        guard items.indices.contains(attachmentIndex) else { return nil }
        self.init(
            messageID: messageID, items: items, selectedID: items[attachmentIndex].id,
            sentAt: sentAt)
        liveChatID = entry.presentationMessage?.chatId
    }
}
