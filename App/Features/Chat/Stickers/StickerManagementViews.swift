import ChahuaAPI
import SwiftUI
import UniformTypeIdentifiers

struct ReactionManagementView: View {
    @ObservedObject var library: StickerLibrary
    let currentUserID: Int32

    @State private var pinnedReactionText = ""

    private let reactionChoices = ["👍", "❤️", "😂", "😮", "😢", "🎉", "👏", "🔥", "🙏", "👀"]

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Pinned Reaction Emojis")
                        Spacer()
                        Text(
                            "\(library.pinnedReactions.count)/\(StickerPreferences.maximumPinnedReactions)"
                        )
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                    TextField("Add up to 5 emoji", text: $pinnedReactionText)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: pinnedReactionText) { _, value in
                            let normalized = StickerPreferences.normalizedPinnedReactions(value)
                            let normalizedText = normalized.joined()
                            if pinnedReactionText != normalizedText {
                                pinnedReactionText = normalizedText
                            }
                            if library.pinnedReactions != normalized {
                                library.setPinnedReactions(normalized)
                            }
                        }
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 38), spacing: 8)],
                        alignment: .leading,
                        spacing: 8
                    ) {
                        ForEach(reactionChoices, id: \.self) { emoji in
                            Button(emoji) { appendPinnedReaction(emoji) }
                                .buttonStyle(.bordered)
                                .disabled(
                                    library.pinnedReactions.count
                                        >= StickerPreferences.maximumPinnedReactions
                                        && !library.pinnedReactions.contains(emoji)
                                )
                                .accessibilityLabel("Pin \(emoji) reaction")
                        }
                    }
                }
                .padding(.vertical, 4)
            } footer: {
                Text("Pinned reactions appear first in the message reaction menu.")
            }
        }
        .navigationTitle("Reaction Management")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: currentUserID) {
            library.setAccount(currentUserID)
            pinnedReactionText = library.pinnedReactions.joined()
        }
        .onChange(of: library.pinnedReactions) { _, reactions in
            let text = reactions.joined()
            if pinnedReactionText != text { pinnedReactionText = text }
        }
    }

    private func appendPinnedReaction(_ emoji: String) {
        var reactions = library.pinnedReactions
        if let index = reactions.firstIndex(of: emoji) {
            reactions.remove(at: index)
        } else if reactions.count < StickerPreferences.maximumPinnedReactions {
            reactions.append(emoji)
        }
        library.setPinnedReactions(reactions)
    }
}

struct StickerPackManagementView: View {
    @ObservedObject var library: StickerLibrary
    let currentUserID: Int32

    @State private var showsCreatePack = false
    @State private var showsShop = false

    @State private var createdPackID: String?

    var body: some View {
        List {
            Section {
                Button {
                    showsShop = true
                } label: {
                    Label("Sticker Shop", systemImage: "bag")
                }
                Button {
                    showsCreatePack = true
                } label: {
                    Label("Create New Pack", systemImage: "plus")
                }.disabled(library.pendingMutationIDs.contains("create-sticker-pack"))
            }

            packsSection
        }
        .navigationTitle("Manage Sticker Packs")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                    .disabled(library.packs.count < 2 || !library.pendingMutationIDs.isEmpty)
                }
            }
        #endif
        .task(id: currentUserID) {
            library.setAccount(currentUserID)
            await library.refresh()
        }
        .refreshable { await library.refresh() }
        .stickerShop(isPresented: $showsShop, library: library)
        .navigationDestination(item: $createdPackID) { packID in
            StickerPackDetailSettingsView(
                library: library, currentUserID: currentUserID, packID: packID)
        }
        .sheet(isPresented: $showsCreatePack) {
            StickerDiscoveryCreateSheet(library: library) { pack in
                showsCreatePack = false
                createdPackID = pack.id
            }.voicePlaybackCover { showsCreatePack = false }
        }
        .alert(
            "Stickers",
            isPresented: Binding(
                get: { library.error != nil }, set: { if !$0 { library.error = nil } })
        ) {
            Button("OK") { library.error = nil }
        } message: {
            Text(currentErrorMessage)
        }
    }

    @ViewBuilder
    private var packsSection: some View {
        Section {
            if library.isLoading && library.packs.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("Loading sticker packs…")
                    Spacer()
                }
            } else if library.packs.isEmpty {
                ContentUnavailableView(
                    "No Sticker Packs", systemImage: "square.stack",
                    description: Text("Create a pack or discover packs to add to your collection."))
            } else {
                ForEach(library.packs) { pack in
                    NavigationLink {
                        StickerPackDetailSettingsView(
                            library: library, currentUserID: currentUserID, packID: pack.id)
                    } label: {
                        StickerPackRow(
                            pack: pack, isOwned: library.isOwnedPack(pack.id),
                            isMutating: library.pendingMutationIDs.contains(pack.id))
                    }
                    .disabled(library.pendingMutationIDs.contains(pack.id))
                }
                .onMove(perform: movePacks)
            }
        } header: {
            Text("Sticker Packs")
        } footer: {
            automaticSortFooter
        }
    }

    @ViewBuilder
    private var automaticSortFooter: some View {
        if library.autoSortPacks
            && library.packs.count > StickerPreferences.automaticSortLimit
        {
            Text("Packs below the first 20 are not auto-sorted.")
        }
    }

    private var currentErrorMessage: String { library.error ?? "" }

    private func movePacks(from source: IndexSet, to destination: Int) {
        guard !source.isEmpty, library.pendingMutationIDs.isEmpty else { return }
        var reordered = library.packs
        reordered.move(fromOffsets: source, toOffset: destination)
        let timestamp = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        let updates = reordered.enumerated().map { index, pack in
            StickerPackOrderUpdate(
                stickerPackId: pack.id, lastUsedOn: timestamp - Int64(index), isAutoSort: nil)
        }
        Task { _ = await library.updatePackOrder(updates) }
    }
}

private struct StickerPackRow: View {
    let pack: StickerPackSummary
    let isOwned: Bool
    let isMutating: Bool

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let preview = pack.previewSticker {
                    StickerMediaView(media: preview.media, emoji: preview.emoji)
                } else {
                    Image(systemName: "square.stack")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 40, height: 40)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if isOwned {
                        Text("Owned")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.tint.opacity(0.14), in: Capsule())
                    }
                    Text(pack.name).lineLimit(1)
                }
                if !isOwned && pack.visibility == .private {
                    Label("Sticker Pack Unavailable", systemImage: "lock").font(.caption)
                        .foregroundStyle(.secondary)
                } else if pack.deletedAt != nil {
                    Label("Deleted pack", systemImage: "trash").font(.caption).foregroundStyle(
                        .secondary)
                } else {
                    Text("\(pack.stickerCount) stickers").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if isMutating { ProgressView().controlSize(.small) }
        }
        .padding(.vertical, 2)
    }
}

struct StickerPackDetailSettingsView: View {
    @ObservedObject var library: StickerLibrary
    let currentUserID: Int32
    let packID: String

    @Environment(\.dismiss) private var dismiss
    @State private var showsRename = false

    @State private var confirmsDelete = false
    @State private var confirmsUnsubscribe = false
    @State private var stickerToEdit: MessageStickerResponse?
    @State private var showsFileImporter = false

    private var detail: StickerPackDetailResponse? { library.packDetails[packID] }
    private var pack: StickerPackSummary? {
        detail?.pack ?? library.packs.first(where: { $0.id == packID })
    }
    private var isOwned: Bool {
        library.isOwnedPack(packID) || pack?.ownerUid == currentUserID
    }

    var body: some View {
        Group {
            if let pack, !pack.canBrowse(by: currentUserID) {
                StickerPackNotice(pack: pack, uid: currentUserID).padding()
            } else if let detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if library.pendingMutationIDs.contains(packID) {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Updating sticker pack…")
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                        }
                        StickerPackNotice(pack: detail.pack, uid: currentUserID).padding(
                            .horizontal)
                        if isOwned {
                            Text("Select a sticker to edit or remove it.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal)
                        }
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 92), spacing: 10)], spacing: 10
                        ) {
                            if isOwned { addStickerCell }
                            ForEach(detail.stickers, id: \.id) { sticker in
                                stickerCell(sticker)
                            }
                        }
                        .padding()
                    }
                }
            } else if library.loadingPackIDs.contains(packID) || library.isLoading {
                StickerLoadingGrid()
            } else {
                ContentUnavailableView(
                    "Sticker Pack Unavailable", systemImage: "square.stack",
                    description: Text("Try refreshing to load this pack."))
            }
        }
        .navigationTitle(pack?.name ?? AppLanguage.localized("Sticker Pack"))
        .voicePlaybackHeader()
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbarContent }
        .task(id: library.packRevisions[packID]) {
            if let pack, pack.canBrowse(by: currentUserID) { _ = await library.loadPack(packID) }
        }
        .onChange(of: library.packs) { _, values in
            if !values.contains(where: { $0.id == packID }) {
                showsRename = false
                stickerToEdit = nil
                dismiss()
            }
        }
        .refreshable { _ = await library.loadPack(packID, force: true) }
        .modifier(
            StickerUploadPresentation(
                library: library, packID: packID, isPresented: $showsFileImporter)
        )
        .sheet(isPresented: $showsRename) {
            if let pack {
                StickerPackEditor(library: library, pack: pack).voicePlaybackCover {
                    showsRename = false
                }
            }
        }
        .sheet(
            isPresented: Binding(
                get: { stickerToEdit != nil }, set: { if !$0 { stickerToEdit = nil } })
        ) {
            if let stickerToEdit {
                StickerEditor(library: library, packID: packID, sticker: stickerToEdit)
                    .voicePlaybackCover { self.stickerToEdit = nil }
            }
        }
        .confirmationDialog("Delete this sticker pack?", isPresented: $confirmsDelete) {
            Button("Delete Pack", role: .destructive) { deletePack() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This pack will leave the shop. Existing subscribers can keep using public packs.")
        }
        .modifier(
            StickerUnsubscribeConfirmation(
                library: library, pack: pack, presented: $confirmsUnsubscribe)
        )
        .alert(
            "Stickers",
            isPresented: Binding(
                get: { library.error != nil }, set: { if !$0 { library.error = nil } })
        ) {
            Button("OK") { library.error = nil }
        } message: {
            Text(currentErrorMessage)
        }
    }

    private var currentErrorMessage: String { library.error ?? "" }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if isOwned {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Edit Sticker Pack", systemImage: "pencil") {
                    showsRename = true
                }
                .disabled(library.pendingMutationIDs.contains(packID))
                Button(role: .destructive) {
                    confirmsDelete = true
                } label: {
                    Label("Delete Pack", systemImage: "trash")
                }
                .disabled(library.pendingMutationIDs.contains(packID))
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Button("Unsubscribe", role: .destructive) { confirmsUnsubscribe = true }
                    .disabled(library.pendingMutationIDs.contains(packID))
            }
        }
    }

    private var addStickerCell: some View {
        Button {
            showsFileImporter = true
        } label: {
            VStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.title2.weight(.medium))
                Text("Add Sticker").font(.caption)
            }
            .frame(maxWidth: .infinity, minHeight: 92)
            .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(library.pendingMutationIDs.contains(packID))
        .accessibilityLabel("Add sticker")
    }

    @ViewBuilder
    private func stickerCell(_ sticker: MessageStickerResponse) -> some View {
        if isOwned {
            Button {
                stickerToEdit = sticker
            } label: {
                stickerTile(sticker)
            }
            .buttonStyle(.plain)
            .disabled(library.pendingMutationIDs.contains(packID))
            .accessibilityLabel(sticker.stickerLabel)
            .accessibilityHint("Edit Sticker")
        } else {
            stickerTile(sticker)
                .accessibilityLabel(sticker.stickerLabel)
        }
    }

    private func stickerTile(_ sticker: MessageStickerResponse) -> some View {
        ZStack(alignment: .topTrailing) {
            StickerMediaView(media: sticker.media, emoji: sticker.emoji)
                .frame(maxWidth: .infinity, minHeight: 92)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            if isOwned {
                Image(systemName: "pencil.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .padding(5)
                    .accessibilityHidden(true)
            }
        }
    }

    private func deletePack() {
        Task { _ = await library.deletePack(id: packID) }
    }
}

/// Both entry points share import validation, security-scoped file lifetime and
/// the metadata editor. Freeze the account and destination before opening Files.
struct StickerUploadPresentation: ViewModifier {
    @ObservedObject var library: StickerLibrary
    let packID: String?
    @Binding var isPresented: Bool
    @State private var target: Target?
    @State private var selection: Selection?

    private struct Target {
        let accountID: Int32
        let packID: String
    }

    private struct Selection: Identifiable {
        let file: StickerImport
        let target: Target
        var id: UUID { file.id }
    }

    func body(content: Content) -> some View {
        content
            .voicePlaybackCovered(selection != nil)
            .onChange(of: isPresented) { _, presented in
                guard presented else { return }
                guard let packID, let accountID = library.accountID, library.isOwnedPack(packID)
                else {
                    isPresented = false
                    return
                }
                target = Target(accountID: accountID, packID: packID)
            }
            .fileImporter(
                isPresented: $isPresented, allowedContentTypes: StickerImport.allowedContentTypes,
                allowsMultipleSelection: false
            ) { result in
                guard let target, target.accountID == library.accountID,
                    library.isOwnedPack(target.packID)
                else { return }
                do {
                    guard let url = try result.get().first else { return }
                    selection = Selection(file: try StickerImport(validating: url), target: target)
                } catch {
                    if (error as NSError).code != NSUserCancelledError {
                        library.error = error.localizedDescription
                    }
                }
            }
            .sheet(item: $selection) { selection in
                StickerUploadSheet(
                    library: library, packID: selection.target.packID,
                    accountID: selection.target.accountID, file: selection.file
                )
                .voicePlaybackCover { self.selection = nil }
            }
            .onChange(of: library.accountID) { _, _ in
                isPresented = false
                selection = nil
                target = nil
            }
            .onChange(of: library.packs) { _, _ in
                if let target, !library.isOwnedPack(target.packID) {
                    isPresented = false
                    selection = nil
                    self.target = nil
                }
            }
    }
}

private final class StickerImport: Identifiable {
    static let maximumFileSize = 10 * 1_024 * 1_024
    static let webM = UTType(filenameExtension: "webm") ?? .movie
    static let allowedContentTypes: [UTType] = [.image, webM]

    let id = UUID()
    let url: URL
    let fileName: String
    let contentType: String
    let isWebM: Bool
    private var hasSecurityScope: Bool

    init(validating url: URL) throws {
        self.url = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()
        do {
            let values = try url.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .nameKey])
            guard let size = values.fileSize, size <= Self.maximumFileSize else {
                throw StickerImportError.fileTooLarge
            }
            let type = values.contentType ?? UTType(filenameExtension: url.pathExtension)
            let extensionIsWebM = url.pathExtension.caseInsensitiveCompare("webm") == .orderedSame
            let isHEIC = type?.identifier == "public.heic" || type?.identifier == "public.heif"
            guard !isHEIC, type?.conforms(to: .image) == true || extensionIsWebM else {
                throw StickerImportError.unsupportedType
            }
            guard let contentType = extensionIsWebM ? "video/webm" : type?.preferredMIMEType else {
                throw StickerImportError.unsupportedType
            }
            fileName = values.name ?? url.lastPathComponent
            self.contentType = contentType
            isWebM = extensionIsWebM
        } catch {
            if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
            hasSecurityScope = false
            throw error
        }
    }

    func releaseSecurityScope() {
        guard hasSecurityScope else { return }
        url.stopAccessingSecurityScopedResource()
        hasSecurityScope = false
    }

    deinit { releaseSecurityScope() }
}

private enum StickerImportError: LocalizedError {
    case fileTooLarge
    case unsupportedType

    var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            AppLanguage.localized("File is too large. Maximum sticker size is 10 MB.")
        case .unsupportedType: AppLanguage.localized("Stickers must be an image or a WebM video.")
        }
    }
}

private struct StickerUploadSheet: View {
    @ObservedObject var library: StickerLibrary
    let packID: String
    let accountID: Int32
    let file: StickerImport

    @Environment(\.dismiss) private var dismiss
    @Environment(\.voicePlaybackHeaderRoute) private var voiceHeaderRoute
    @State private var caption = StickerCaption()
    @State private var isUploading = false
    @State private var uploadError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Preview") {
                    StickerImportPreview(file: file)
                        .frame(maxWidth: .infinity, minHeight: 180)
                }
                StickerCaptionFields(caption: $caption).disabled(isUploading)
            }
            .formStyle(.grouped)
            .navigationTitle("Add Sticker")
            .voicePlaybackHeader()
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isUploading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isUploading {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Add") { addSticker() }
                            .disabled(
                                !caption.canCreate
                                    || library.accountID != accountID
                                    || !library.isOwnedPack(packID))
                    }
                }
            }
        }
        .environment(
            \.voicePlaybackHeaderRoute,
            voiceHeaderRoute?.guarded { action in
                if !isUploading { action() }
            }
        )
        .interactiveDismissDisabled(isUploading)
        .onDisappear { file.releaseSecurityScope() }
        .alert(
            "Couldn’t add sticker",
            isPresented: Binding(
                get: { uploadError != nil }, set: { if !$0 { uploadError = nil } })
        ) {
            Button("OK") { uploadError = nil }
        } message: {
            Text(uploadError ?? "")
        }
    }

    private func addSticker() {
        let emoji = caption.trimmedEmoji
        let name = caption.submittedName
        guard caption.canCreate, !isUploading,
            library.accountID == accountID, library.isOwnedPack(packID)
        else { return }
        isUploading = true
        let upload = StickerUpload(
            fileURL: file.url, fileName: file.fileName, contentType: file.contentType)
        Task {
            defer { isUploading = false }
            guard library.accountID == accountID, library.isOwnedPack(packID) else { return }
            guard
                await library.addSticker(toPack: packID, upload: upload, emoji: emoji, name: name)
                    != nil
            else {
                guard library.accountID == accountID else { return }
                uploadError =
                    library.error
                    ?? AppLanguage.localized("Couldn’t add sticker. Please try again.")
                library.error = nil
                return
            }
            dismiss()
        }
    }
}

private struct StickerImportPreview: View {
    let file: StickerImport
    @State private var previewImage: Image?
    @State private var previewLoaded = false

    var body: some View {
        Group {
            if file.isWebM {
                VStack(spacing: 10) {
                    Image(systemName: "film")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text(file.fileName).lineLimit(1)
                }
            } else if let previewImage {
                previewImage.resizable().scaledToFit()
            } else if previewLoaded {
                ContentUnavailableView("Preview unavailable", systemImage: "photo")
            } else {
                ProgressView()
            }
        }
        .accessibilityLabel("Sticker preview")
        .task(id: file.id) {
            guard !file.isWebM else { return }
            defer { previewLoaded = true }
            // AsyncImage uses URLSession, which cannot load security-scoped local file URLs.
            #if os(macOS)
                if let image = NSImage(contentsOf: file.url) {
                    previewImage = Image(nsImage: image)
                }
            #else
                if let image = UIImage(contentsOfFile: file.url.path) {
                    previewImage = Image(uiImage: image)
                }
            #endif
        }
    }
}
