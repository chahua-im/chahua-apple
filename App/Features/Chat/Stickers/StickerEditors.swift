import ChahuaAPI
import SwiftUI

struct StickerEditor: View {
    @ObservedObject var library: StickerLibrary
    let packID: String
    let sticker: MessageStickerResponse
    @Environment(\.dismiss) private var dismiss
    @State private var caption: StickerCaption
    @State private var confirmsRemoval = false
    @State private var saving = false
    @State private var failure: String?

    init(library: StickerLibrary, packID: String, sticker: MessageStickerResponse) {
        self.library = library
        self.packID = packID
        self.sticker = sticker
        _caption = State(initialValue: .init(emoji: sticker.emoji, name: sticker.name ?? ""))
    }

    private var hasChanges: Bool {
        caption.trimmedEmoji != sticker.emoji || caption.trimmedName != (sticker.name ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Preview") {
                    StickerMediaView(media: sticker.media, emoji: caption.emoji)
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .accessibilityLabel(sticker.stickerLabel)
                }
                StickerCaptionFields(caption: $caption, editing: true)
                Button("Remove Sticker", role: .destructive) { confirmsRemoval = true }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle("Edit Sticker")
            .voicePlaybackHeader()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Save") { submit(removing: false) }
                            .disabled(
                                !caption.canEdit || !hasChanges
                                    || library.pendingMutationIDs.contains(packID))
                    }
                }
            }
            .confirmationDialog("Remove this sticker from the pack?", isPresented: $confirmsRemoval)
            {
                Button("Remove Sticker", role: .destructive) { submit(removing: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Existing messages and favorite stickers won’t be removed.")
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
            .frame(width: 440, height: 540)
        #endif
    }

    private func submit(removing: Bool) {
        guard !saving, library.isOwnedPack(packID) else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            let success: Bool
            if removing {
                success = await library.removeSticker(fromPack: packID, stickerID: sticker.id)
            } else {
                success = await library.editSticker(
                    packID: packID, stickerID: sticker.id, caption: caption)
            }
            if success {
                dismiss()
            } else {
                failure = library.error
                library.error = nil
            }
        }
    }
}

struct StickerPackEditor: View {
    @ObservedObject var library: StickerLibrary
    let pack: StickerPackSummary
    @State private var name: String
    @State private var visibility: StickerPackVisibility
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(library: StickerLibrary, pack: StickerPackSummary) {
        self.library = library
        self.pack = pack
        _name = State(initialValue: pack.name)
        _visibility = State(initialValue: pack.visibility)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Pack name", text: $name)
                Picker("Pack visibility", selection: $visibility) {
                    Text("Public").tag(StickerPackVisibility.public)
                    Text("Private").tag(StickerPackVisibility.private)
                }
                if visibility == .private {
                    Text(
                        "Subscribers can’t use this pack while it’s private. Their subscriptions will be kept."
                    )
                    .foregroundStyle(.red)
                }
                if let error = library.error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle("Edit Sticker Pack")
            .voicePlaybackHeader()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Save") {
                            guard !saving, library.isOwnedPack(pack.id) else { return }
                            saving = true
                            Task {
                                defer { saving = false }
                                if await library.updatePack(
                                    id: pack.id, name: trimmed, visibility: visibility) != nil
                                {
                                    dismiss()
                                }
                            }
                        }
                        .disabled(
                            trimmed.isEmpty || trimmed.unicodeScalars.count > 255
                                || (trimmed == pack.name && visibility == pack.visibility))
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
            .frame(width: 420, height: 290)
        #endif
    }
}
