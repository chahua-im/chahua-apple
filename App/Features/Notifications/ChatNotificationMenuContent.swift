import ChahuaAPI
import SwiftUI

enum ChatNotificationState {
    case on, muted, temporary

    init(chat: ChatListItem, defaults: NotificationSettingsResponse?, now: Date = .now) {
        if chat.notificationPermanentlyMuted(defaults: defaults)
            || NotificationMuteDeadline.isIndefinite(chat.mutedUntil)
        {
            self = .muted
        } else if let until = chat.mutedUntil, until > now {
            self = .temporary
        } else {
            self = .on
        }
    }

    static func unmute(
        _ chat: ChatListItem, defaults: NotificationSettingsResponse, now: Date = .now
    )
        -> UpdateNotificationSettingRequest
    {
        let keepException = chat.muteOverride == false && (chat.mutedUntil ?? .distantPast) > now
        return .init(
            mode: keepException || defaults.mutedByDefault(kind: chat.kind)
                ? .alwaysUnmuted : .inherit)
    }
}

/// Opening the menu leaves settings unchanged; only choosing an item invokes the update.
struct ChatNotificationMenuContent: View {
    let chat: ChatListItem
    let defaults: NotificationSettingsResponse?
    var groupDetails = false
    /// Nil means Unmute; the caller resolves account defaults before applying it.
    let onUpdate: (UpdateNotificationSettingRequest?) -> Void

    var body: some View {
        let state = ChatNotificationState(chat: chat, defaults: defaults)
        if state != .on {
            Button("Unmute", systemImage: "bell") { onUpdate(nil) }
        }
        if state == .on || (groupDetails && state == .temporary) {
            Menu(
                state == .temporary ? LocalizedStringKey("Change mute duration") : "Mute for…",
                systemImage: "bell.badge"
            ) {
                muteDuration("Mute for 1 hour", seconds: 3_600)
                muteDuration("Mute for 8 hours", seconds: 28_800)
                muteDuration("Mute for 1 day", seconds: 86_400)
                muteDuration("Mute for 7 days", seconds: 604_800)
            }
        }
        if !groupDetails {
            Menu("Customize", systemImage: "slider.horizontal.3") {
                notificationChoice(
                    "Always notify", mode: .alwaysUnmuted, selected: chat.muteOverride == false)
                notificationChoice(
                    "Always mute", mode: .alwaysMuted, selected: chat.muteOverride == true)
                notificationChoice(
                    "Use account default", mode: .inherit, selected: chat.muteOverride == nil)
            }
        }
        if state != .muted {
            Divider()
            Button("Mute forever", systemImage: "bell.slash", role: .destructive) {
                onUpdate(.init(mode: .alwaysMuted))
            }
        }
    }

    private func muteDuration(_ title: LocalizedStringKey, seconds: Int) -> some View {
        Button(title) { onUpdate(.init(mode: .temporarilyMuted, durationSeconds: seconds)) }
    }

    private func notificationChoice(
        _ title: LocalizedStringKey, mode: NotificationSettingMode, selected: Bool
    ) -> some View {
        Button {
            onUpdate(.init(mode: mode))
        } label: {
            HStack {
                Text(title)
                if selected { Image(systemName: "checkmark") }
            }
        }
    }
}
