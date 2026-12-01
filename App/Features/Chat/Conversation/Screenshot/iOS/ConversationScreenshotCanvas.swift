#if os(iOS)
    import Combine
    import SwiftUI
    import UIKit

    struct ConversationScreenshotCanvas: View {
        let image: UIImage
        @StateObject private var navigation = ConversationScreenshotNavigation()

        var body: some View {
            GeometryReader { geometry in
                HStack(alignment: .top, spacing: 8) {
                    ConversationScreenshotImageScroll(image: image, navigation: navigation)
                        .background(Color(uiColor: .systemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        }
                        .shadow(color: .black.opacity(0.08), radius: 14, y: 5)
                        .frame(maxWidth: 640, maxHeight: .infinity)

                    minimap(maxHeight: max(44, min(200, geometry.size.height * 0.45)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }

        private func minimap(maxHeight: CGFloat) -> some View {
            let scale = min(22 / image.size.width, maxHeight / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let viewport = navigation.viewport
            return Image(uiImage: image)
                .resizable()
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(.primary.opacity(0.18), lineWidth: 0.5)
                }
                .overlay(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.accentColor.opacity(0.08))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(Color.accentColor, lineWidth: 1.5)
                        }
                        .frame(
                            width: size.width * viewport.width,
                            height: size.height * viewport.height
                        )
                        .offset(x: size.width * viewport.minX, y: size.height * viewport.minY)
                }
                .shadow(color: .black.opacity(0.06), radius: 4, y: 2)
                .frame(width: 44, height: max(44, size.height), alignment: .top)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            navigation.navigate(
                                to: CGPoint(
                                    x: (gesture.location.x - (44 - size.width) / 2) / size.width,
                                    y: gesture.location.y / size.height))
                        }
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Screenshot navigator")
                .accessibilityValue(
                    Text(
                        verbatim: Double(viewport.minY).formatted(
                            .percent.precision(.fractionLength(0))))
                )
                .accessibilityHint("Drag to navigate the screenshot.")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment:
                        navigation.navigate(
                            to: CGPoint(x: viewport.midX, y: viewport.midY + viewport.height * 0.8))
                    case .decrement:
                        navigation.navigate(
                            to: CGPoint(x: viewport.midX, y: viewport.midY - viewport.height * 0.8))
                    @unknown default:
                        break
                    }
                }
        }
    }

    /// Coordinates are fractions of the complete image, not scrollable-distance fractions.
    enum ConversationScreenshotScrollGeometry {
        static func viewport(
            offset: CGPoint, viewportSize: CGSize, contentSize: CGSize
        ) -> CGRect {
            guard contentSize.width > 0, contentSize.height > 0 else {
                return CGRect(x: 0, y: 0, width: 1, height: 1)
            }
            let left = min(contentSize.width, max(0, offset.x))
            let top = min(contentSize.height, max(0, offset.y))
            let right = min(contentSize.width, max(left, offset.x + viewportSize.width))
            let bottom = min(contentSize.height, max(top, offset.y + viewportSize.height))
            return CGRect(
                x: left / contentSize.width, y: top / contentSize.height,
                width: (right - left) / contentSize.width,
                height: (bottom - top) / contentSize.height)
        }

        static func offset(
            centering point: CGPoint, viewportSize: CGSize, contentSize: CGSize,
            insets: UIEdgeInsets
        ) -> CGPoint {
            CGPoint(
                x: min(
                    max(-insets.left, contentSize.width - viewportSize.width + insets.right),
                    max(-insets.left, point.x * contentSize.width - viewportSize.width / 2)),
                y: min(
                    max(-insets.top, contentSize.height - viewportSize.height + insets.bottom),
                    max(-insets.top, point.y * contentSize.height - viewportSize.height / 2)))
        }
    }

    @MainActor
    private final class ConversationScreenshotNavigation: ObservableObject {
        @Published private(set) var viewport = CGRect(x: 0, y: 0, width: 1, height: 1)
        weak var scrollView: ConversationScreenshotScrollView?
        private var pendingViewport: CGRect?

        func navigate(to center: CGPoint) {
            scrollView?.navigate(to: center)
        }

        func updateViewport(_ rect: CGRect) {
            // Layout and zoom delegates can run during a SwiftUI update. Coalesce
            // those publications without decoding or copying the screenshot.
            let publicationPending = pendingViewport != nil
            pendingViewport = rect
            guard !publicationPending else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let pendingViewport else { return }
                self.pendingViewport = nil
                if viewport != pendingViewport { viewport = pendingViewport }
            }
        }
    }

    // iOS 17 SwiftUI cannot observe/set arbitrary scroll offsets while also
    // preserving a pinch-zoom focal point. UIScrollView owns those coordinates;
    // SwiftUI owns the card, thumbnail, navigation controls, and presentation.
    private struct ConversationScreenshotImageScroll: UIViewRepresentable {
        let image: UIImage
        let navigation: ConversationScreenshotNavigation

        func makeUIView(context: Context) -> ConversationScreenshotScrollView {
            let view = ConversationScreenshotScrollView()
            view.navigation = navigation
            navigation.scrollView = view
            view.setImage(image)
            return view
        }

        func updateUIView(_ view: ConversationScreenshotScrollView, context: Context) {
            view.setImage(image)
        }

        static func dismantleUIView(
            _ view: ConversationScreenshotScrollView, coordinator: Void
        ) {
            view.navigation?.scrollView = nil
            view.navigation = nil
        }
    }

    private final class ConversationScreenshotScrollView: UIScrollView, UIScrollViewDelegate {
        weak var navigation: ConversationScreenshotNavigation?
        private let imageView = UIImageView()
        private var laidOutSize = CGSize.zero
        private var isLayingOutImage = false

        init() {
            super.init(frame: .zero)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 4
            contentInsetAdjustmentBehavior = .never
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            backgroundColor = .clear
            imageView.contentMode = .scaleToFill
            imageView.isAccessibilityElement = true
            imageView.accessibilityLabel = AppLanguage.localized("Long Screenshot")
            addSubview(imageView)
        }

        required init?(coder: NSCoder) { nil }

        func setImage(_ image: UIImage) {
            guard imageView.image !== image else { return }
            imageView.image = image
            laidOutSize = .zero
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !isLayingOutImage, bounds.width > 0, bounds.height > 0,
                let image = imageView.image, image.size.width > 0, image.size.height > 0,
                laidOutSize != bounds.size
            else { return }

            isLayingOutImage = true
            let hasPreviousLayout = laidOutSize != .zero
            let center = CGPoint(
                x: contentSize.width > 0
                    ? (contentOffset.x + laidOutSize.width / 2) / contentSize.width : 0.5,
                y: contentSize.height > 0
                    ? (contentOffset.y + laidOutSize.height / 2) / contentSize.height : 0)
            let previousZoom = zoomScale
            setZoomScale(1, animated: false)
            let size = CGSize(
                width: bounds.width, height: bounds.width * image.size.height / image.size.width)
            imageView.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            laidOutSize = bounds.size
            setZoomScale(previousZoom, animated: false)
            centerShortImage()
            contentOffset = ConversationScreenshotScrollGeometry.offset(
                centering: hasPreviousLayout ? center : CGPoint(x: 0.5, y: 0),
                viewportSize: bounds.size, contentSize: contentSize, insets: contentInset)
            isLayingOutImage = false
            publishViewport()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard !isLayingOutImage else { return }
            centerShortImage()
            publishViewport()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isLayingOutImage else { return }
            publishViewport()
        }

        func navigate(to center: CGPoint) {
            setContentOffset(
                ConversationScreenshotScrollGeometry.offset(
                    centering: center, viewportSize: bounds.size,
                    contentSize: contentSize, insets: contentInset),
                animated: false)
            publishViewport()
        }

        private func centerShortImage() {
            let horizontal = max(0, (bounds.width - contentSize.width) / 2)
            let vertical = max(0, (bounds.height - contentSize.height) / 2)
            let insets = UIEdgeInsets(
                top: vertical, left: horizontal, bottom: vertical, right: horizontal)
            if contentInset != insets { contentInset = insets }
        }

        private func publishViewport() {
            navigation?.updateViewport(
                ConversationScreenshotScrollGeometry.viewport(
                    offset: contentOffset, viewportSize: bounds.size, contentSize: contentSize))
        }
    }
#endif
