#if os(iOS)
    import SwiftUI
    import UIKit

    /// UIHostingConfiguration's SwiftUI audio surface has no detached paint-completion
    /// contract. Mirror its inactive native geometry instead: no player/controller,
    /// audio fetch, progress restoration, fabricated waveform, or playback attachment.
    @MainActor
    final class ConversationScreenshotVoiceView: UIView {
        private let metrics: VoiceMessageBubbleMetrics
        private let rightToLeft: Bool
        private let circle = UIView(frame: .zero)
        private let symbol = UIImageView(frame: .zero)
        private let baseline = UIView(frame: .zero)
        private let status = UILabel(frame: .zero)

        init(presentation: TimelineRowPresentation) {
            metrics = presentation.voiceMetrics
            rightToLeft = presentation.environment.layoutDirection == .rightToLeft
            super.init(frame: .zero)
            clipsToBounds = true
            isUserInteractionEnabled = false
            let outgoing: Bool
            if case .message(let row) = presentation.row {
                outgoing = row.isOutgoing
            } else {
                outgoing = false
            }
            let blue = UIColor(VoicePlaybackCapsule.blue)
            let accent: UIColor = outgoing ? .white : blue
            circle.backgroundColor = outgoing ? .white : blue
            circle.layer.cornerRadius = metrics.circleSize / 2
            symbol.image = UIImage(
                systemName: presentation.audioURL == nil ? "exclamationmark" : "play.fill")
            symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
                pointSize: metrics.bodySize, weight: .semibold)
            symbol.tintColor = outgoing ? blue : .white
            symbol.contentMode = .center
            baseline.backgroundColor = accent.withAlphaComponent(0.28)
            baseline.layer.cornerRadius = 1
            status.font = .monospacedDigitSystemFont(ofSize: metrics.captionSize, weight: .regular)
            status.textColor = accent.withAlphaComponent(0.8)
            status.textAlignment = .left
            status.adjustsFontSizeToFitWidth = true
            status.minimumScaleFactor = 0.7
            let language = AppLanguage(rawValue: presentation.environment.language)
            status.text =
                presentation.audioURL == nil
                ? AppLanguage.localized("Audio unavailable", language: language)
                : AppLanguage.localized("Voice message", language: language)
            addSubview(circle)
            circle.addSubview(symbol)
            addSubview(baseline)
            addSubview(status)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            let stacked = metrics.isStacked(width: bounds.width)
            let centerX =
                stacked
                ? bounds.midX
                : rightToLeft ? bounds.maxX - metrics.targetSize / 2 : metrics.targetSize / 2
            circle.frame = CGRect(
                x: centerX - metrics.circleSize / 2,
                y: (metrics.targetSize - metrics.circleSize) / 2,
                width: metrics.circleSize, height: metrics.circleSize)
            symbol.frame = circle.bounds
            if stacked {
                baseline.frame = CGRect(
                    x: 0, y: metrics.targetSize + 6 + metrics.waveformHeight / 2 - 1,
                    width: bounds.width, height: 2)
            } else {
                baseline.frame = CGRect(
                    x: rightToLeft ? 0 : metrics.targetSize + 10,
                    y: metrics.targetSize / 2 - 1,
                    width: max(0, bounds.width - metrics.targetSize - 10), height: 2)
            }
            status.frame = CGRect(
                x: 0, y: metrics.targetSize + 6 + (stacked ? metrics.waveformHeight + 6 : 0),
                width: metrics.statusWidth(for: bounds.width), height: metrics.statusHeight)
        }
    }
#endif
