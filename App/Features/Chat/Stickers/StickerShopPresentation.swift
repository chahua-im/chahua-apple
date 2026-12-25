import ChahuaAPI
import SwiftUI

extension View {
    func stickerShop(
        isPresented: Binding<Bool>, library: StickerLibrary,
        onSend: ((MessageStickerResponse) async -> Bool)? = nil
    ) -> some View {
        modifier(
            StickerShopPresentation(isPresented: isPresented, library: library, onSend: onSend))
    }
}

private struct StickerShopPresentation: ViewModifier {
    @Binding var isPresented: Bool
    @ObservedObject var library: StickerLibrary
    let onSend: ((MessageStickerResponse) async -> Bool)?
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    func body(content: Content) -> some View {
        let content = content.voicePlaybackCovered(isPresented)
            .preference(key: VoicePlaybackCoverPreference.self, value: isPresented)
        #if os(iOS)
            if sizeClass == .compact {
                content.fullScreenCover(isPresented: $isPresented) {
                    StickerShopSheet(library: library, onSend: onSend)
                        .voicePlaybackCover { isPresented = false }
                }
            } else {
                content.sheet(isPresented: $isPresented) {
                    wideSheet
                }
            }
        #else
            content.sheet(isPresented: $isPresented) {
                StickerShopSheet(library: library, onSend: onSend)
                    .voicePlaybackCover { isPresented = false }
                    .frame(width: 980, height: 720)
            }
        #endif
    }

    #if os(iOS)
        @ViewBuilder
        private var wideSheet: some View {
            if #available(iOS 18, *) {
                // New SDKs default to form sizing; the shop needs a large page sheet.
                wideSheetContent.presentationSizing(.page)
            } else {
                wideSheetContent
            }
        }

        private var wideSheetContent: some View {
            StickerShopSheet(library: library, onSend: onSend)
                .voicePlaybackCover { isPresented = false }
                .frame(minWidth: 720, idealWidth: 1060, minHeight: 540, idealHeight: 784)
                .presentationDetents([.large])
        }
    #endif
}

private struct StickerShopSheet: View {
    @ObservedObject var library: StickerLibrary
    let onSend: ((MessageStickerResponse) async -> Bool)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            StickerDiscoveryView(library: library, onClose: { dismiss() }, onSend: onSend)
        }
    }
}
