import ChahuaAPI
import CoreGraphics
import Foundation

#if os(iOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

extension TimelineForwardedCardView {
    func configureCard(
        _ binding: TimelineRowBinding, row: TimelineMessageRow,
        layout: TimelineForwardedCardLayout, visible: Bool
    ) {
        let environment = binding.presentation.environment
        let message = row.entry.remoteMessage
        let enabled =
            !binding.context.isInteractionPreview && !binding.actions.isSelectingMessages
            && binding.actions.canOpenCard(message)
        let outgoing = row.isOutgoing
        let render: ([String]) -> Void = { [weak self] lines in
            self?.configure(
                lines: lines, fontSize: environment.bodySize,
                footerFontSize: environment.caption2Size,
                layout: layout, outgoing: outgoing, enabled: enabled)
        }
        guard let message, message.messageType == .invite,
            let code = GroupInviteLink.code(from: message.message ?? ""),
            let load = binding.actions.loadInviteCard, !binding.context.isInteractionPreview
        else {
            inviteCard = nil
            render(binding.presentation.forwardedCardLines)
            return
        }
        if inviteCard?.code != code {
            inviteCard = GroupInviteTimelineCard(code: code, load: load)
        }
        inviteCard?.bind(
            view: self, layout: layout, displayScale: environment.displayScale,
            mediaContext: binding.mediaContext, visible: visible, render: render)
    }
}

/// The native timeline measures three lines up front. Reuse that geometry as the
/// lightweight card arrives so a lookup cannot move the user's scroll position.
@MainActor
final class GroupInviteTimelineCard {
    let code: String
    private let load: (String) async throws -> GroupInviteCard
    private var render: (([String]) -> Void)?
    private var task: Task<Void, Never>?
    private var card: GroupInviteCard?
    private var issue: String?
    private var avatar: TimelineAvatarView?
    private weak var view: TimelineForwardedCardView?
    private var mediaContext: AppMediaContext?
    private var scale: CGFloat = 1
    private var diameter: CGFloat = 0
    private var visible = false

    init(code: String, load: @escaping (String) async throws -> GroupInviteCard) {
        self.code = code
        self.load = load
    }

    deinit { task?.cancel() }

    func bind(
        view: TimelineForwardedCardView, layout: TimelineForwardedCardLayout, displayScale: CGFloat,
        mediaContext: AppMediaContext?, visible: Bool, render: @escaping ([String]) -> Void
    ) {
        self.view = view
        self.render = render
        self.mediaContext = mediaContext
        scale = displayScale
        diameter = min(44, layout.dividerFrame.minY - 8, layout.size.width / 4)
        update()
        setVisible(visible)
    }

    func setVisible(_ visible: Bool) {
        self.visible = visible
        avatar?.setVisible(visible)
        guard visible else {
            task?.cancel()
            task = nil
            if card != nil || issue != nil {
                card = nil
                issue = nil
                update()
            }
            return
        }
        guard task == nil else { return }
        task = Task { [weak self, code, load] in
            do {
                let response = try await load(code)
                guard !Task.isCancelled else { return }
                self?.card = response
                self?.update()
                if let expiry = response.expiresAt {
                    while expiry > Date() {
                        try await Task.sleep(
                            for: .seconds(min(86_400, expiry.timeIntervalSinceNow)))
                    }
                    guard !Task.isCancelled else { return }
                    self?.update()
                }
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case APIError.http(400, _), APIError.http(404, _):
                    self?.issue = AppLanguage.localized("This invitation could not be found.")
                case APIError.http(410, _):
                    self?.issue = AppLanguage.localized(
                        "This invitation has expired or been revoked.")
                default: self?.issue = AppLanguage.localized("Could not load invite")
                }
                self?.update()
            }
        }
    }

    private func update() {
        let title = AppLanguage.localized("Group invitation")
        if let card, card.expiresAt.map({ $0 > Date() }) ?? true {
            let avatar = self.avatar ?? TimelineAvatarView(frame: .zero)
            if self.avatar == nil {
                self.avatar = avatar
                view?.addSubview(avatar)
            }
            avatar.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            avatar.configure(
                url: card.avatar.flatMap(URL.init(string:)), name: card.name,
                userID: nil, diameter: diameter, displayScale: scale, mediaContext: mediaContext)
            avatar.setVisible(visible)
            let description =
                card.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            render?([
                card.name,
                description.isEmpty ? AppLanguage.localized("Tap to preview") : description, title,
            ])
        } else {
            clearAvatar()
            let status =
                card != nil
                ? AppLanguage.localized("This invitation has expired or been revoked.")
                : issue ?? AppLanguage.localized("Loading invitations…")
            render?([title, status, AppLanguage.localized("Tap to preview")])
        }
    }

    func labelFrame(_ frame: CGRect) -> CGRect {
        guard let avatar, frame.minY < avatar.frame.maxY else { return frame }
        let inset = min(frame.width, diameter + 8)
        return CGRect(
            x: frame.minX + inset, y: frame.minY, width: frame.width - inset, height: frame.height)
    }

    private func clearAvatar() {
        avatar?.clear()
        avatar?.removeFromSuperview()
        avatar = nil
    }

    func clear() {
        render = nil
        setVisible(false)
        clearAvatar()
        mediaContext = nil
    }
}

extension TimelineBubbleActions {
    /// Invite cards deliberately open a preview; activation never redeems an invitation.
    func canOpenCard(_ message: MessageResponse?) -> Bool {
        guard let message else { return false }
        if message.messageType == .invite {
            return openLink != nil && GroupInviteLink.code(from: message.message ?? "") != nil
        }
        return openForwardedMessages != nil
    }

    func openCard(_ message: MessageResponse) {
        if message.messageType == .invite {
            guard let code = GroupInviteLink.code(from: message.message ?? ""),
                let url = GroupInviteLink.url(code: code)
            else { return }
            openLink?(url)
        } else {
            openForwardedMessages?(message)
        }
    }
}
