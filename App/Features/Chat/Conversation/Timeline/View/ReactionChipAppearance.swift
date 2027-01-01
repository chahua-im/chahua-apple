import ChahuaAPI
import QuartzCore

extension ReactionSummary {
    var chipAccessibilityLabel: String {
        if reactedByMe == nil {
            return AppLanguage.localized(
                "\(emoji), \(count) reactions. Your reaction status is unknown.")
        }
        return AppLanguage.localized("\(emoji), \(count) reactions")
    }
}

// Both native timeline hosts position chip contents using precomputed frames.
// Draw inside those bounds so unknown ownership never changes the row layout.
final class ReactionChipOutline {
    let layer = CAShapeLayer()

    init() {
        layer.fillColor = nil
        layer.lineDashPattern = [3, 3]
        layer.isHidden = true
    }

    func layout(in bounds: CGRect) {
        guard !layer.isHidden else { return }
        let rect = bounds.insetBy(dx: 1, dy: 1)
        guard !rect.isEmpty else { return }
        layer.path = CGPath(
            roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2,
            transform: nil)
    }
}
