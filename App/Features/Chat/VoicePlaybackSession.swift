import ChahuaAPI
import Combine
import Foundation

/// Authenticated shell playback ownership. Rows can disappear or be recycled without
/// owning the active player's lifetime; recording previews remain local controllers.
@MainActor
final class VoicePlaybackSession: ObservableObject {
    struct Identity: Hashable {
        let chatID: String
        let messageID: MessageID
        let captured: Bool
        let fileID: String?

        init(_ message: MessageResponse, fileID: String? = nil) {
            self.fileID = fileID
            chatID = message.chatId
            messageID = message.id
            captured = message.clientGeneratedId.hasPrefix("captured-")
        }
    }

    /// File messages can contain several independent audio tracks, some unavailable.
    static func canPlay(_ message: MessageResponse, fileID: String?) -> Bool {
        guard !message.isDeleted else { return false }
        if let fileID {
            return message.attachments.contains {
                $0.id == fileID && $0.state == .available
                    && $0.kind.lowercased().hasPrefix("audio/")
            }
        }
        return !message.attachments.contains { $0.state == .unavailable }
    }

    struct Progress {
        let position: TimeInterval
        let hasPlayed: Bool
    }

    var progress: [Identity: Progress] = [:]

    static let shared = VoicePlaybackSession()
    @Published private(set) var controller: VoicePlaybackController?
    @Published private(set) var speed: Float
    static let speeds: [Float] = [1, 1.25, 1.5, 1.75, 2]
    private static let speedKey = "voicePlaybackSpeed"

    private init() {
        let saved = UserDefaults.standard.float(forKey: Self.speedKey)
        speed = Self.speeds.contains(saved) ? saved : 1
    }

    func adopt(_ controller: VoicePlaybackController) {
        guard self.controller !== controller else { return }
        let previous = self.controller
        self.controller = controller
        // Mounted rows keep prepared audio; offscreen rows keep only elapsed state.
        previous?.pause()
        previous?.releaseIfUnowned()
        controller.setSpeed(speed)
    }

    func remove(_ controller: VoicePlaybackController) {
        if self.controller === controller { self.controller = nil }
    }

    func setSpeed(_ speed: Float) {
        guard Self.speeds.contains(speed) else { return }
        self.speed = speed
        UserDefaults.standard.set(speed, forKey: Self.speedKey)
        controller?.setSpeed(speed)
    }

    func resetSpeed(in defaults: UserDefaults) {
        defaults.removeObject(forKey: Self.speedKey)
        speed = 1
        controller?.setSpeed(speed)
    }

    func dismiss() {
        let previous = controller
        controller = nil
        previous?.pause()
        previous?.releaseIfUnowned()
    }

    /// Source-message events do not replace media metadata from a saved or forwarded read.
    func receive(_ change: ConversationChange) {
        guard let identity = controller?.identity, !identity.captured else { return }
        switch change {
        case .realtime(let event):
            switch event {
            case .messageDeleted(let message):
                receive(.realtime(.messageUpdated(message.redactedForDeletion())))
            case .message(let message), .messageUpdated(let message):
                guard Identity(message, fileID: identity.fileID) == identity else { return }
                if message.attachments.isEmpty || !Self.canPlay(message, fileID: identity.fileID) {
                    controller?.receive(message)
                    progress.removeValue(forKey: identity)
                }
            case .messagesBulkDeleted(let payload):
                if payload.chatId == identity.chatID
                    && payload.messageIds.contains(identity.messageID)
                {
                    if let message = controller?.message {
                        controller?.receive(message.redactedForDeletion())
                    }
                    progress.removeValue(forKey: identity)
                }
            default: break
            }
        case .syncHistoryInvalidated(let chatID, _):
            if chatID == identity.chatID { controller?.stop() }
        case .reset:
            stop()
        default: break
        }
    }

    /// Call at sign-out/account invalidation, not when navigating away from a chat.
    func stop() {
        let previous = controller
        controller = nil
        previous?.stop()
        progress.removeAll()
    }
}
