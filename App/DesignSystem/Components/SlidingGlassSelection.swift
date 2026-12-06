import SwiftUI

/// A single selection surface moves between tab bounds without replacing the glass.
struct SlidingGlassSelection<Selection: Equatable>: View {
    let selection: Selection
    let frame: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        lens
            .position(x: frame.midX, y: frame.midY)
            .animation(reduceMotion ? nil : .snappy(duration: 0.32), value: frame)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var lens: some View {
        if #available(iOS 26, macOS 26, *), !reduceMotion {
            restingSelection.keyframeAnimator(initialValue: 0.0, trigger: selection) {
                resting, lift in
                let progress = min(1, max(0, lift))
                let expansion = 10 * progress
                resting
                    .opacity(1 - progress)
                    .overlay {
                        // Expand the lens bounds symmetrically so the glass can refract
                        // the content it passes over without leaving the tab centerline.
                        Color.clear
                            .frame(width: frame.width + expansion, height: frame.height + expansion)
                            .glassEffect(
                                progress > 0 ? .clear : .identity, in: Capsule(style: .circular)
                            )
                            .opacity(progress)
                    }
            } keyframes: { _ in
                CubicKeyframe(1.0, duration: 0.08)
                LinearKeyframe(1.0, duration: 0.12)
                CubicKeyframe(0.0, duration: 0.20)
            }
        } else {
            restingSelection
        }
    }

    private var restingSelection: some View {
        Capsule(style: .circular)
            .fill(Color.primary.opacity(0.12))
            .frame(width: frame.width, height: frame.height)
    }
}
