import ChahuaAPI
import SwiftUI

extension StickerPackSummary {
    func canBrowse(by uid: Int32?) -> Bool {
        if ownerUid == uid { return deletedAt == nil }
        return visibility == .public && (deletedAt == nil || isSubscribed)
    }

    func applying(_ event: StickerPackChangedPayload) -> Self {
        guard event.updatedAt >= updatedAt else { return self }
        return Self(
            id: id, ownerUid: ownerUid, ownerName: ownerName, name: event.name,
            description: event.description, createdAt: createdAt, updatedAt: event.updatedAt,
            stickerCount: event.stickerCount, isSubscribed: isSubscribed,
            previewSticker: event.previewStickers.first, visibility: event.visibility,
            deletedAt: event.deletedAt)
    }
}

extension StickerPackDiscoveryItem {
    func applying(_ event: StickerPackChangedPayload) -> Self {
        guard event.updatedAt >= pack.updatedAt else { return self }
        return Self(
            pack: pack.applying(event), previewStickers: event.previewStickers,
            recentSubscriberCount: recentSubscriberCount, subscriberCount: subscriberCount)
    }
}

struct StickerPackNotice: View {
    let pack: StickerPackSummary
    let uid: Int32?

    var body: some View {
        if !pack.canBrowse(by: uid) {
            if pack.deletedAt != nil {
                Label("This pack is no longer available.", systemImage: "trash")
            } else {
                Label(
                    "This pack is private. You can use it again if the owner makes it public.",
                    systemImage: "lock")
            }
        } else if pack.deletedAt != nil {
            Label(
                "This pack was deleted. You can use it until you unsubscribe.", systemImage: "trash"
            )
        }
    }
}

struct StickerUnsubscribeConfirmation: ViewModifier {
    @ObservedObject var library: StickerLibrary
    let pack: StickerPackSummary?
    @Binding var presented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Remove this pack from your collection?", isPresented: $presented,
            titleVisibility: .visible, presenting: pack
        ) { pack in
            Button("Unsubscribe", role: .destructive) {
                Task { _ = await library.setSubscribed(false, pack: pack) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pack in
            if pack.deletedAt != nil && pack.visibility == .public {
                Text(
                    "You can’t subscribe again after leaving this deleted pack. Your favorite stickers will stay in Favorites."
                )
            }
        }
    }
}

struct StickerLoadingGrid: View {
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], spacing: 8) {
            ForEach(0..<8) { _ in
                RoundedRectangle(cornerRadius: 12).fill(.quaternary).aspectRatio(
                    1, contentMode: .fit)
            }
        }
        .padding(8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading sticker pack…")
    }
}
