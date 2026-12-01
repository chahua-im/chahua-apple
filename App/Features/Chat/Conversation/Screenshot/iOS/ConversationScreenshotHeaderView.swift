#if os(iOS)
    import ChahuaAPI
    import SwiftUI
    import UIKit

    /// Native counterparts of AvatarView/ThreadAvatarView keep the export's identity
    /// composition while allowing its media to prepare in a detached hierarchy.
    @MainActor
    final class ConversationScreenshotHeaderView: UIView {
        private static let inset: CGFloat = 16
        private static let diameter: CGFloat = 36
        private static let gap: CGFloat = 12
        private static let titleFont = UIFont.systemFont(ofSize: 17, weight: .semibold)
        private static let summaryFont = UIFont.systemFont(ofSize: 13)
        private static let summaryGap: CGFloat = 3
        private static let ruleHeight: CGFloat = 0.5
        private let avatar = TimelineAvatarView(frame: .zero)
        private let titleLabel = UILabel(frame: .zero)
        private let summaryLabel = UILabel(frame: .zero)
        private let bottomRule = UIView(frame: .zero)
        private var secondaryAvatar: TimelineAvatarView?
        private var threadSymbol: UIImageView?
        private var badge: UIView?
        private var badgeRing: UIView?

        static func height(for request: ConversationScreenshotRequest) -> CGFloat {
            let heights = textHeights(
                title: request.title, summary: request.transcriptSummary,
                width: ConversationScreenshotRenderer.width - 2 * inset - diameter - gap)
            let textHeight = heights.title + summaryGap + heights.summary
            return ceil(max(diameter, textHeight) * 2) / 2 + 2 * inset + ruleHeight
        }

        init(request: ConversationScreenshotRequest, mediaContext: AppMediaContext?) {
            super.init(frame: .zero)
            backgroundColor = ConversationScreenshotRenderer.backgroundColor(isDark: request.isDark)
            isUserInteractionEnabled = false
            titleLabel.text = request.title
            titleLabel.font = Self.titleFont
            titleLabel.textColor = UIColor.label.resolvedColor(
                with: UITraitCollection(userInterfaceStyle: request.isDark ? .dark : .light))
            titleLabel.numberOfLines = 0
            titleLabel.lineBreakMode = .byWordWrapping
            summaryLabel.text = request.transcriptSummary
            summaryLabel.font = Self.summaryFont
            let traits = UITraitCollection(userInterfaceStyle: request.isDark ? .dark : .light)
            summaryLabel.textColor = UIColor.secondaryLabel.resolvedColor(with: traits)
            summaryLabel.numberOfLines = 0
            summaryLabel.lineBreakMode = .byWordWrapping
            bottomRule.backgroundColor = UIColor.separator.resolvedColor(with: traits)
            addSubview(avatar)
            addSubview(titleLabel)
            addSubview(summaryLabel)
            addSubview(bottomRule)
            avatar.configure(
                url: request.chat.chatAvatarURL, name: request.chat.chatDisplayName,
                userID: request.chat.kind == .dm ? request.chat.peer?.uid : nil,
                diameter: Self.diameter, displayScale: ConversationScreenshotRenderer.scale,
                mediaContext: mediaContext)
            guard request.threadID != nil else { return }
            if request.chat.kind == .dm {
                let badge = makeBadge()
                badge.backgroundColor = UIColor(ChahuaTheme.accent)
                let symbol = UIImageView(
                    image: UIImage(systemName: "bubble.left.and.bubble.right.fill"))
                symbol.tintColor = .white
                symbol.contentMode = .scaleAspectFit
                badge.addSubview(symbol)
                threadSymbol = symbol
            } else if let sender = request.threadRoot?.sender,
                let name = sender.name, !name.isEmpty
            {
                let badge = makeBadge()
                let secondary = TimelineAvatarView(frame: .zero)
                secondary.configure(
                    url: sender.avatarUrl.flatMap(URL.init(string:)), name: name,
                    userID: sender.uid, diameter: 20,
                    displayScale: ConversationScreenshotRenderer.scale, mediaContext: mediaContext)
                badge.addSubview(secondary)
                secondaryAvatar = secondary
            }
        }

        required init?(coder: NSCoder) { nil }

        func clear() {
            avatar.clear()
            secondaryAvatar?.clear()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let avatarX = rtl ? bounds.width - Self.inset - Self.diameter : Self.inset
            let contentHeight = bounds.height - Self.ruleHeight
            avatar.frame = CGRect(
                x: avatarX, y: (contentHeight - Self.diameter) / 2,
                width: Self.diameter, height: Self.diameter)
            let titleX = rtl ? Self.inset : avatar.frame.maxX + Self.gap
            let textWidth = bounds.width - 2 * Self.inset - Self.diameter - Self.gap
            let heights = Self.textHeights(
                title: titleLabel.text ?? "", summary: summaryLabel.text ?? "", width: textWidth)
            let textHeight = heights.title + Self.summaryGap + heights.summary
            titleLabel.frame = CGRect(
                x: titleX, y: (contentHeight - textHeight) / 2,
                width: textWidth, height: heights.title)
            summaryLabel.frame = CGRect(
                x: titleX, y: titleLabel.frame.maxY + Self.summaryGap,
                width: textWidth, height: heights.summary)
            bottomRule.frame = CGRect(
                x: 0, y: contentHeight, width: bounds.width, height: Self.ruleHeight)
            let badgeX = rtl ? avatar.frame.minX - 2 : avatar.frame.maxX - 20 + 2
            badgeRing?.frame = CGRect(
                x: badgeX - 2, y: avatar.frame.minY - 4, width: 24, height: 24)
            badge?.frame = CGRect(x: 2, y: 2, width: 20, height: 20)
            secondaryAvatar?.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
            threadSymbol?.frame = CGRect(x: 10 / 3, y: 10 / 3, width: 40 / 3, height: 40 / 3)
        }

        private static func textHeights(title: String, summary: String, width: CGFloat)
            -> (title: CGFloat, summary: CGFloat)
        {
            func height(_ text: String, font: UIFont) -> CGFloat {
                let measured = (text as NSString).boundingRect(
                    with: CGSize(width: width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: font], context: nil)
                return ceil(measured.height * 2) / 2
            }
            return (height(title, font: titleFont), height(summary, font: summaryFont))
        }

        private func makeBadge() -> UIView {
            let ring = UIView(frame: .zero)
            ring.layer.cornerRadius = 12
            ring.backgroundColor = backgroundColor
            let view = UIView(frame: .zero)
            view.layer.cornerRadius = 10
            ring.addSubview(view)
            addSubview(ring)
            badgeRing = ring
            badge = view
            return view
        }
    }
#endif
