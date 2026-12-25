import ChahuaMarkdown
import Foundation

public enum MessagePreviewRenderer {
    public enum AttachmentKind: Sendable {
        case photo, video, voice, file

        init(type: MessageType, mime: String) {
            if type == .file {
                self = .file
                return
            }
            if type == .audio {
                self = .voice
                return
            }
            let mime = mime.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if mime.hasPrefix("image/") {
                self = .photo
            } else if mime.hasPrefix("video/") {
                self = .video
            } else {
                self = .file
            }
        }
    }

    public struct Labels: Sendable {
        public let attachment: String
        public let deleted: String
        public let image: String
        public let invite: String
        public let sticker: String
        public let video: String
        public let voiceMessage: String
        public let forwarded: String
        public let pendingAudio: String
        public let nestedForward: String
        public let unavailable: String
        public let share: String
        let separator: String
        let group: @Sendable (AttachmentKind, Int) -> String

        public init(
            attachment: String,
            deleted: String,
            image: String,
            invite: String,
            sticker: String,
            video: String,
            voiceMessage: String,
            forwarded: String = "[Forwarded Messages]",
            pendingAudio: String = "[Pending voice message]",
            nestedForward: String = "[Forwarded Messages]",
            unavailable: String = "[Unavailable message]",
            share: String = "[Share]",
            separator: String = ", ",
            group: @escaping @Sendable (AttachmentKind, Int) -> String = { kind, count in
                switch kind {
                case .photo: count == 1 ? "1 photo" : "\(count) photos"
                case .video: count == 1 ? "1 video" : "\(count) videos"
                case .file: count == 1 ? "1 file" : "\(count) files"
                case .voice: "\(count) voice messages"
                }
            }
        ) {
            self.attachment = attachment
            self.deleted = deleted
            self.image = image
            self.invite = invite
            self.sticker = sticker
            self.video = video
            self.voiceMessage = voiceMessage
            self.forwarded = forwarded
            self.pendingAudio = pendingAudio
            self.nestedForward = nestedForward
            self.unavailable = unavailable
            self.share = share
            self.separator = separator
            self.group = group
        }
    }

    public static func render(_ preview: MessagePreview, labels: Labels) -> String {
        if preview.isDeleted { return labels.deleted }
        if let summary = sharedLinkSummary(preview, labels: labels) { return summary }

        switch preview.messageType {
        case .forwarded:
            return labels.forwarded
        case .placeholder:
            switch preview.message {
            case "pendingAudio": return labels.pendingAudio
            case "nestedForward": return labels.nestedForward
            default: return labels.unavailable
            }
        case .invite:
            return labels.invite
        case .sticker:
            return preview.sticker?.summary(label: labels.sticker) ?? labels.sticker
        default:
            let prefix = attachmentPrefix(
                preview.attachments, type: preview.messageType, labels: labels)

            guard let message = preview.message,
                !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return prefix }

            let renderedMessage = singleLine(
                expandingMentions(in: message, mentions: preview.mentions))
            return prefix.isEmpty ? renderedMessage : "\(prefix) \(renderedMessage)"
        }
    }

    /// Share titles are literal server text, never Markdown or mention syntax.
    public static func sharedLinkSummary(_ preview: MessagePreview, labels: Labels) -> String? {
        guard !preview.isDeleted, preview.messageType == .text,
            preview.attachments.isEmpty, preview.sticker == nil,
            let source = preview.message?.trimmingCharacters(in: .whitespacesAndNewlines),
            bareHTTPURLPattern.firstMatch(
                in: source, range: NSRange(source.startIndex..., in: source)) != nil,
            let previews = preview.metadata?.linkPreviews, previews.count == 1,
            let link = previews.first, link.status == .ready,
            let sourceURL = normalizedHTTPURL(source),
            let previewURL = normalizedHTTPURL(link.url), sourceURL == previewURL
        else { return nil }
        let title = link.title.flatMap { $0.isEmpty ? nil : $0 } ?? previewURL.host ?? ""
        return labels.share + singleLine(title)
    }

    private static func normalizedHTTPURL(_ source: String) -> URL? {
        guard var components = URLComponents(string: source),
            let scheme = components.scheme?.lowercased(),
            scheme == "https" || scheme == "http",
            let host = components.host, !host.isEmpty
        else { return nil }
        components.scheme = scheme
        components.host = host.lowercased()
        if components.port == (scheme == "https" ? 443 : 80) { components.port = nil }
        if components.path.isEmpty { components.path = "/" }
        return components.url?.standardized
    }

    private static let bareHTTPURLPattern = try! NSRegularExpression(
        pattern: #"^https?://\S+$"#, options: .caseInsensitive)
    private static let newlinePattern = try! NSRegularExpression(pattern: #"\R+"#)

    private static func singleLine(_ text: String) -> String {
        guard text.rangeOfCharacter(from: .newlines) != nil else { return text }
        return newlinePattern.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }

    /// Prefixes are literal text. Only the following caption participates in Markdown and mentions.
    public static func attachmentPrefix(
        _ attachments: some Collection<MessagePreviewAttachment>, type: MessageType, labels: Labels
    ) -> String {
        guard let first = attachments.first else {
            if type == .file { return labels.attachment }
            if type == .audio { return labels.voiceMessage }
            return ""
        }
        let count = attachments.count
        if count == 1 {
            switch AttachmentKind(type: type, mime: first.kind) {
            case .photo: return labels.image
            case .video: return labels.video
            case .voice: return labels.voiceMessage
            case .file:
                guard let name = first.fileName?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !name.isEmpty
                else { return labels.attachment }
                return labels.attachment + " " + singleLine(name)
            }
        }
        if type == .file || type == .audio {
            return "[" + labels.group(type == .file ? .file : .voice, count) + "]"
        }
        // At most three kinds; keep the first-seen order even with interleaved albums.
        var groups: [(kind: AttachmentKind, count: Int)] = []
        for attachment in attachments {
            let kind = AttachmentKind(type: type, mime: attachment.kind)
            if let index = groups.firstIndex(where: { $0.kind == kind }) {
                groups[index].count += 1
            } else {
                groups.append((kind, 1))
            }
        }
        return "["
            + groups.map { labels.group($0.kind, $0.count) }.joined(separator: labels.separator)
            + "]"
    }

    private static func expandingMentions(in text: String, mentions: [MentionInfo]) -> String {
        let matches = PersonalMention.tokens(in: text)
        guard !matches.isEmpty else { return text }

        var names: [Int32: String] = [:]
        for mention in mentions {
            if let name = mention.username, !name.isEmpty { names[mention.uid] = name }
        }

        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let name = names[match.uid] ?? "User \(match.uid)"
            result.replaceCharacters(in: match.range, with: "@\(name)")
        }
        return result as String
    }
}
