import ChahuaAPI
import SwiftUI

struct StickerPickerView: View {
    @ObservedObject var library: StickerLibrary
    let isEnabled: Bool
    let onSelect: (MessageStickerResponse) async -> Bool
    @State private var selectedPackID: String?
    @State private var isSending = false
    @State private var showsDiscovery = false
    @State private var showsUpload = false

    @State private var searching = false
    @State private var preview: Selection?
    @State private var confirmUnsubscribe = false
    private struct Selection: Identifiable { let id: String }
    private var selectedPack: StickerPackSummary? {
        guard let selectedPackID else { return nil }
        return library.packs.first { $0.id == selectedPackID }
    }

    private var canUpload: Bool {
        selectedPackID.map { library.isOwnedPack($0) } == true
    }

    private var stickers: [MessageStickerResponse] {
        guard let selectedPackID else { return library.favorites }
        return library.packDetails[selectedPackID]?.stickers ?? []
    }

    private var isLoading: Bool {
        if let selectedPackID { return library.loadingPackIDs.contains(selectedPackID) }
        return library.isLoading
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if let error = library.error {
                HStack {
                    Text(error).font(.caption).lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Retry") { Task { await reload() } }
                }
                .padding(8)
            }
            ZStack {
                browsing.opacity(searching ? 0 : 1)
                    .allowsHitTesting(!searching).accessibilityHidden(searching)
                if searching {
                    StickerSearchView(library: library, onClose: { searching = false }, tile: tile)
                        .id(library.accountID)
                }
            }
        }
        .frame(height: 260)
        .background(.background)
        .task { await library.refresh() }
        .stickerShop(isPresented: $showsDiscovery, library: library, onSend: onSelect)
        .modifier(
            StickerUploadPresentation(
                library: library, packID: selectedPackID, isPresented: $showsUpload)
        )
        .modifier(
            StickerUnsubscribeConfirmation(
                library: library, pack: selectedPack, presented: $confirmUnsubscribe)
        )
        .sheet(item: $preview) { item in
            if let uid = library.accountID {
                StickerPackSheet(
                    stickerID: item.id, library: library, currentUserID: uid,
                    onSend: isEnabled ? onSelect : nil
                )
                .voicePlaybackCover { preview = nil }
            }
        }
        .task(
            id: selectedPack.map { PackRequest(id: $0.id, revision: library.packRevisions[$0.id]) }
        ) {
            if let pack = selectedPack, pack.canBrowse(by: library.accountID) {
                _ = await library.loadPack(pack.id)
            }
        }
        .onChange(of: library.packs) { _, packs in
            if let selectedPackID, !packs.contains(where: { $0.id == selectedPackID }) {
                self.selectedPackID = nil
            }
        }
        .onChange(of: library.accountID) { _, _ in
            selectedPackID = nil
            searching = false
            preview = nil
            showsDiscovery = false
        }
    }

    private struct PackRequest: Equatable {
        let id: String
        let revision: Int?
    }

    private var browsing: some View {
        VStack(spacing: 0) {
            ScrollView {
                if let pack = selectedPack,
                    !pack.canBrowse(by: library.accountID) || pack.deletedAt != nil
                {
                    VStack(spacing: 6) {
                        StickerPackNotice(pack: pack, uid: library.accountID)
                        Button("Unsubscribe", role: .destructive) { confirmUnsubscribe = true }
                            .disabled(library.pendingMutationIDs.contains(pack.id))
                    }.font(.callout).padding(8)
                }
                if canUpload {
                    Button {
                        showsUpload = true
                    } label: {
                        Label("Add Sticker", systemImage: "plus")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(
                        isSending
                            || selectedPackID.map { library.pendingMutationIDs.contains($0) }
                                == true
                    )
                }
                if selectedPack?.canBrowse(by: library.accountID) == false {
                    EmptyView()
                } else if stickers.isEmpty {
                    Group {
                        if isLoading || (!library.hasLoadedLibrary && library.error == nil) {
                            StickerLoadingGrid()
                        } else {
                            Text(
                                selectedPackID == nil
                                    ? LocalizedStringKey("No favorite stickers yet")
                                    : "No stickers in this pack"
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity)
                    .padding(24)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 4)], spacing: 4) {
                        ForEach(stickers, id: \.id) { sticker in tile(sticker, selectedPackID) }
                    }
                    .padding(8)
                }
            }
            Divider()
            HStack(spacing: 0) {
                Button {
                    searching = true
                } label: {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44).contentShape(
                        Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Search stickers").help("Search stickers")
                packTabs
                shopButton.padding(.trailing, 8)
            }
        }
    }

    private func tile(_ sticker: MessageStickerResponse, _ packID: String?) -> StickerPickerTile {
        StickerPickerTile(
            library: library, sticker: sticker, enabled: isEnabled && !isSending,
            preview: { preview = Selection(id: sticker.id) },
            send: {
                guard !isSending && isEnabled else { return }
                isSending = true
                Task {
                    defer { isSending = false }
                    guard await onSelect(sticker) else { return }
                    library.recordFavoriteUse(sticker)
                    if let packID { await library.recordPackUse(packID) }
                }
            })
    }

    private var packTabs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                packTab(id: nil, name: AppLanguage.localized("Favorites")) {
                    Image(systemName: "heart.fill").font(.title3)
                }
                ForEach(library.packs) { pack in
                    packTab(id: pack.id, name: pack.name) {
                        if !pack.canBrowse(by: library.accountID) {
                            Image(systemName: "lock").font(.title3)
                        } else if let preview = pack.previewSticker {
                            StickerMediaView(media: preview.media, emoji: preview.emoji)
                                .frame(width: 32, height: 32)
                        } else {
                            Image(systemName: "square.stack").font(.title3)
                        }
                    }
                }

            }
            .padding(.horizontal, 12)
            #if os(macOS)
                .background {
                    StickerPackWheelScrollMarker()
                    .frame(width: 0, height: 0)
                }
            #endif
        }
        // Unlike .hidden, .never overrides macOS “Always show scroll bars”;
        // a legacy scroller otherwise steals height from the 44pt pack tabs.
        .scrollIndicators(.never)
        .frame(height: 44)
    }

    private var shopButton: some View {
        Button {
            showsDiscovery = true
        } label: {
            Image(systemName: "bag")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 36)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(library.accountID == nil)
        .accessibilityLabel("Sticker Shop")
        .help("Sticker Shop")
    }

    private func packTab<Content: View>(
        id: String?, name: String, @ViewBuilder content: () -> Content
    ) -> some View {
        Button {
            selectedPackID = id
        } label: {
            content()
                .frame(width: 44, height: 44)
                .background(
                    selectedPackID == id ? Color.accentColor.opacity(0.15) : .clear,
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selectedPackID == id ? .isSelected : [])
        .help(name)
    }

    private func reload() async {
        await library.refresh()
        if let selectedPackID { _ = await library.loadPack(selectedPackID, force: true) }
    }
}

struct StickerPickerTile: View {
    @ObservedObject var library: StickerLibrary
    let sticker: MessageStickerResponse
    let enabled: Bool
    let preview: () -> Void
    let send: () -> Void

    var body: some View {
        Button(action: send) {
            StickerMediaView(media: sticker.media, emoji: sticker.emoji)
                .frame(width: 72, height: 72)
                .frame(maxWidth: .infinity, minHeight: 80)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel("Send \(sticker.stickerLabel) sticker")
        .help(sticker.stickerLabel)
        .contextMenu {
            Button("Preview", systemImage: "eye", action: preview)
            Button(
                library.isFavorite(sticker) ? LocalizedStringKey("Unfavorite") : "Favorite",
                systemImage: library.isFavorite(sticker) ? "heart.slash" : "heart"
            ) { Task { await library.toggleFavorite(sticker) } }
            .disabled(library.pendingMutationIDs.contains(sticker.id))
        }
    }
}
