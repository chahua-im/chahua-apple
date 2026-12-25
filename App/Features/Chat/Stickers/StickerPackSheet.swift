import ChahuaAPI
import SwiftUI

struct StickerPackSheet: View {
    let stickerID: String
    @ObservedObject var library: StickerLibrary
    let currentUserID: Int32
    var onSend: ((MessageStickerResponse) async -> Bool)?
    @State private var isSending = false
    @State private var confirmsUnsubscribe = false
    @Environment(\.dismiss) private var dismiss
    @State private var selectedSticker: MessageStickerResponse?
    @State private var packID: String?
    @State private var isLoading = true
    @State private var hasLoaded = false

    private var packDetail: StickerPackDetailResponse? {
        guard let packID else { return nil }
        return library.packDetails[packID]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let sticker = selectedSticker {
                        StickerMediaView(media: sticker.media, emoji: sticker.emoji)
                            .frame(width: 176, height: 176)
                            .accessibilityLabel(sticker.stickerLabel)
                        if !sticker.preview.caption.isEmpty {
                            Text(verbatim: sticker.preview.caption).font(.title2)
                        }
                        if let pack = packDetail?.pack {
                            StickerPackNotice(pack: pack, uid: library.accountID)
                            VStack(spacing: 4) {
                                Text(pack.name).font(.headline)
                                Text("\(pack.stickerCount) stickers").font(.subheadline)
                                    .foregroundStyle(.secondary)
                                if let description = pack.description, !description.isEmpty {
                                    Text(description).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            .multilineTextAlignment(.center)
                        }
                        HStack {
                            Button {
                                Task { await library.toggleFavorite(sticker) }
                            } label: {
                                Label(
                                    library.isFavorite(sticker) ? "Unfavorite" : "Favorite",
                                    systemImage: library.isFavorite(sticker)
                                        ? "heart.fill" : "heart"
                                )
                            }
                            .disabled(library.pendingMutationIDs.contains(sticker.id))
                            if let onSend {
                                Button("Send", systemImage: "paperplane") {
                                    isSending = true
                                    Task {
                                        defer { isSending = false }
                                        if await onSend(sticker) {
                                            dismiss()
                                            library.recordFavoriteUse(sticker)
                                            if let packID { await library.recordPackUse(packID) }
                                        }
                                    }
                                }.disabled(isSending)
                            }
                        }
                        .buttonStyle(.bordered)
                        Group {
                            if let pack = packDetail?.pack {
                                if pack.ownerUid == currentUserID {
                                    NavigationLink("Manage Pack") {
                                        StickerPackDetailSettingsView(
                                            library: library, currentUserID: currentUserID,
                                            packID: pack.id)
                                    }
                                } else if pack.isSubscribed {
                                    Button("Unsubscribe", role: .destructive) {
                                        confirmsUnsubscribe = true
                                    }
                                    .disabled(library.pendingMutationIDs.contains(pack.id))
                                } else if pack.deletedAt == nil && pack.visibility == .public {
                                    Button("Subscribe") {
                                        Task { _ = await library.setSubscribed(true, pack: pack) }
                                    }.disabled(library.pendingMutationIDs.contains(pack.id))
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        // Action-state labels switch as a whole; do not morph
                        // inserted letters or button widths during a mutation.
                        .transaction {
                            $0.animation = nil
                            $0.disablesAnimations = true
                        }
                        if let detail = packDetail {
                            Divider()
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 80), spacing: 4)], spacing: 4
                            ) {
                                ForEach(detail.stickers, id: \.id) { item in
                                    Button {
                                        selectedSticker = item
                                    } label: {
                                        StickerMediaView(media: item.media, emoji: item.emoji)
                                            .frame(width: 72, height: 72)
                                            .frame(maxWidth: .infinity, minHeight: 80)
                                            .background(
                                                selectedSticker?.id == item.id
                                                    ? Color.accentColor.opacity(0.15) : .clear,
                                                in: RoundedRectangle(cornerRadius: 8)
                                            )
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(item.stickerLabel)
                                    .accessibilityAddTraits(
                                        selectedSticker?.id == item.id ? .isSelected : [])
                                }
                            }
                        } else if hasLoaded, packID == nil {
                            Text("No pack is available for this sticker.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if isLoading {
                        if selectedSticker == nil {
                            RoundedRectangle(cornerRadius: 16).fill(.quaternary).frame(
                                width: 176, height: 176)
                        }
                        StickerLoadingGrid()
                    }
                    if let error = library.error {
                        VStack(spacing: 8) {
                            Text(error).font(.subheadline).foregroundStyle(.secondary)
                            Button("Retry") { Task { await load(force: true) } }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(20)
            }
            .navigationTitle("Stickers")
            .voicePlaybackHeader()
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
            .frame(width: 440, height: 620)
        #else
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        #endif
        .modifier(
            StickerUnsubscribeConfirmation(
                library: library, pack: packDetail?.pack, presented: $confirmsUnsubscribe)
        )
        .task(id: library.contentRevision) { await load() }
        .onChange(of: library.accountID) { _, _ in dismiss() }
    }

    private func load(force: Bool = false) async {
        let preferredID = selectedSticker?.id ?? stickerID
        isLoading = true
        hasLoaded = false
        if let packID, library.packDetails[packID] == nil {
            self.packID = nil
            selectedSticker = nil
        }
        defer { if !Task.isCancelled { isLoading = false } }
        guard let detail = await library.loadSticker(stickerID), !Task.isCancelled else { return }
        selectedSticker = detail.sticker
        packID = detail.pack?.id
        if let packID {
            let result = await library.loadPack(packID, force: force)
            guard !Task.isCancelled else { return }
            if let item = result?.stickers.first(where: { $0.id == preferredID }) {
                selectedSticker = item
            }
            if result == nil, library.error == nil { self.packID = nil }
        }
        hasLoaded = true
    }
}
