import SwiftUI

/// Use the measured rows, not the scroll viewport, to size a forwarding sheet.
enum ForwardSheetLayout {
    nonisolated static let transitionDuration = 0.24

    nonisolated static func fittedHeight(contentHeight: CGFloat, maximumHeight: CGFloat) -> CGFloat
    {
        min(max(160, ceil(contentHeight)), maximumHeight)
    }

    nonisolated static func modalHeightLimit(in availableHeight: CGFloat) -> CGFloat {
        floor((availableHeight > 0 ? availableHeight : 800) * 0.8)
    }

    nonisolated static func fitsHalfHeight(contentHeight: CGFloat, fullHeight: CGFloat) -> Bool {
        fullHeight > 0 && contentHeight > 0 && contentHeight <= fullHeight / 2
    }
}

struct ForwardSheetSizing: ViewModifier {
    let contentHeight: CGFloat
    let isPreview: Bool
    let availableHeight: CGFloat
    var initialPreviewHeight: CGFloat = 360
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @State private var selectedDetent = PresentationDetent.large
        @State private var userSelectedHeight = false
        @State private var fullHeight: CGFloat = 0
    #endif

    private var fittedContentHeight: CGFloat {
        contentHeight > 0 ? contentHeight : initialPreviewHeight
    }

    private var modalHeight: CGFloat {
        ForwardSheetLayout.fittedHeight(
            contentHeight: fittedContentHeight,
            maximumHeight: ForwardSheetLayout.modalHeightLimit(in: availableHeight))
    }

    func body(content: Content) -> some View {
        #if os(macOS)
            // Use the presenting viewport rather than measuring the sheet
            // itself: the viewport must not shrink as the sheet fits its rows.
            content
                .frame(width: 420, height: modalHeight)
                .background(ForwardMacSheetResize(height: modalHeight, animated: !reduceMotion))
        #else
            if horizontalSizeClass == .regular {
                if #available(iOS 18.0, *) {
                    content
                        .frame(idealWidth: 540, idealHeight: modalHeight)
                        .presentationSizing(.fitted)
                        .presentationDetents([.height(modalHeight)])
                } else {
                    content
                        .frame(idealWidth: 540, idealHeight: modalHeight)
                        .presentationDetents([.height(modalHeight)])
                }
            } else {
                content
                    .presentationDetents(
                        [.medium, .large],
                        selection: Binding(
                            get: { selectedDetent },
                            set: { value in
                                if value != selectedDetent {
                                    userSelectedHeight = true
                                    selectedDetent = value
                                }
                            })
                    )
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: { height in
                        if selectedDetent == .large {
                            fullHeight = max(fullHeight, height)
                            updateAutomaticHeight()
                        }
                    }
                    .onChange(of: contentHeight) { _, _ in updateAutomaticHeight() }
                    .onChange(of: isPreview) { _, _ in updateAutomaticHeight() }
            }
        #endif
    }

    #if os(iOS)
        private func updateAutomaticHeight() {
            guard !userSelectedHeight else { return }
            let fits =
                isPreview
                && ForwardSheetLayout.fitsHalfHeight(
                    contentHeight: contentHeight, fullHeight: fullHeight)
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                selectedDetent = fits ? .medium : .large
            }
        }
    #endif
}
