import ChahuaAPI
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct GroupEditDraft {
    private let initialName: String
    private let initialDescription: String
    var name: String
    var description: String

    init(name: String, description: String) {
        initialName = name
        initialDescription = description
        self.name = name
        self.description = description
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasChanges: Bool { name != initialName || description != initialDescription }

    // Omit untouched fields so a concurrent edit by another admin survives.
    func update(avatarImageID: String?) -> UpdateGroupBody? {
        let changedName = name != initialName && trimmedName != initialName
        guard !trimmedName.isEmpty,
            changedName || description != initialDescription || avatarImageID != nil
        else { return nil }
        return UpdateGroupBody(
            name: changedName ? trimmedName : nil,
            description: description != initialDescription ? description : nil,
            avatarImageId: avatarImageID)
    }

    @MainActor
    func submit(
        to store: ChatStore, chatID: String, avatarImageID: String?,
        authorized: () -> Bool, onSuccess: () -> Void
    ) async throws {
        guard authorized(), !Task.isCancelled, let body = update(avatarImageID: avatarImageID)
        else { return }
        _ = try await store.updateGroup(chatID: chatID, body: body)
        guard authorized(), !Task.isCancelled else { return }
        onSuccess()
    }
}

struct GroupEditingView: View {
    @ObservedObject var store: ChatStore
    @ObservedObject var exitGuard: FormExitGuard
    let exitOwner: UUID
    let info: GroupInfoResponse
    let onBack: () -> Void
    let onSaved: () -> Void
    @State private var draft: GroupEditDraft
    @State private var uploadedAvatarID: String?
    @State private var saved = false
    @State private var selectingAvatar = false
    @State private var busy = false
    @State private var error: String?
    @State private var avatar: LocalOutgoingAttachment?
    @State private var progress = 0.0
    @State private var uploadingAvatar = false
    @State private var task: Task<Void, Never>?
    @State private var directory: URL
    @State private var sessionRevision: Int
    @State private var accountUID: Int32?
    @State private var accessRevoked = false

    init(
        store: ChatStore, exitGuard: FormExitGuard, exitOwner: UUID,
        info: GroupInfoResponse,
        onBack: @escaping () -> Void, onSaved: @escaping () -> Void = {}
    ) {
        self.store = store
        self.exitGuard = exitGuard
        self.exitOwner = exitOwner
        self.info = info
        self.onBack = onBack
        self.onSaved = onSaved
        _accountUID = State(initialValue: store.currentUserProfile?.uid)
        _sessionRevision = State(initialValue: store.sessionRevision)
        _directory = State(
            initialValue: FileManager.default.temporaryDirectory.appendingPathComponent(
                "group-avatar-\(UUID().uuidString)", isDirectory: true))
        _draft = State(
            initialValue: GroupEditDraft(name: info.name ?? "", description: info.description ?? "")
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Button {
                    selectingAvatar = true
                } label: {
                    VStack(spacing: 8) {
                        if let avatar {
                            AvatarFrame(diameter: 76) { _ in
                                LocalOutgoingImagePreview(path: avatar.previewPath)
                            }
                        } else {
                            AvatarView(
                                url: info.avatar.flatMap(URL.init(string:)),
                                displayName: draft.name, diameter: 76)
                        }
                        Text("Change photo").foregroundStyle(.tint)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                if uploadingAvatar { ProgressView(value: progress) }
                if let error { Text(error).foregroundStyle(.red) }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Group name").foregroundStyle(.secondary)
                    TextField("Name", text: $draft.name)
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .padding(12)
                        .background(.background, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("Group name")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Description").foregroundStyle(.secondary)
                    TextEditor(text: $draft.description)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 108)
                        .padding(8)
                        .background(.background, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("Description")
                }
            }
            .frame(maxWidth: 520)
            .padding(16)
            .frame(maxWidth: .infinity)
        }
        .background(ChahuaTheme.secondaryBackground)
        .disabled(busy || !authorized)
        .navigationTitle("")
        .navigationBarBackButtonHidden(true)
        .modifier(GroupInfoRootNavigation(hidesModalToolbar: true))
        #if os(iOS)
            // The editor owns its header. Retain the swipe-to-exit guard.
            .toolbar(.hidden, for: .navigationBar)
            .formBackProtection(exitGuard, onBack: onBack)
        #endif
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                CircularHeaderButton(systemImage: "xmark") { exitGuard.requestExit(onBack) }
                    .accessibilityLabel("Cancel")
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Edit group")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .layoutPriority(1)
                saveButton
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial)
        }
        .fileImporter(isPresented: $selectingAvatar, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url):
                task = Task { await importAvatar(url) }
            case .failure:
                self.error = AppLanguage.localized(
                    "Couldn’t open this image. Choose another photo.")
            }
        }
        .onChange(of: isDirty, initial: true) { _, _ in refreshExitProtection() }
        .onChange(of: busy) { _, _ in refreshExitProtection() }
        .onChange(of: authorized) { _, allowed in
            if !allowed {
                accessRevoked = true
                task?.cancel()
            }
            refreshExitProtection()
        }
        .onReceive(store.chatAccessInvalidations) { chatID in
            guard chatID == info.id else { return }
            accessRevoked = true
            task?.cancel()
            refreshExitProtection()
        }
        .onDisappear {
            task?.cancel()
            let directory = directory
            Task.detached { try? FileManager.default.removeItem(at: directory) }
        }
    }

    @ViewBuilder
    private var saveButton: some View {
        let button = Button {
            task = Task { await save() }
        } label: {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Text("Save").fontWeight(.semibold)
            }
        }
        .accessibilityLabel("Save")
        .accessibilityIdentifier("group-edit-save")
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .disabled(
            busy || !authorized || draft.trimmedName.isEmpty
                || (avatar == nil && draft.update(avatarImageID: nil) == nil))
        if #available(iOS 26, macOS 26, *) {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }

    private var authorized: Bool {
        guard let current = store.groupInfoByChatID[info.id] else { return false }
        return !accessRevoked && accountUID != nil
            && accountUID == store.currentUserProfile?.uid
            && sessionRevision == store.sessionRevision
            && current.kind == .group && current.myRole == .admin
    }

    private var isDirty: Bool {
        draft.hasChanges || avatar != nil
    }

    private func refreshExitProtection() {
        guard authorized, !saved else {
            exitGuard.unregister(owner: exitOwner)
            return
        }
        exitGuard.update(
            owner: exitOwner, isDirty: isDirty, isSubmitting: busy,
            accountID: accountUID, sessionRevision: sessionRevision)
    }

    private func save() async {
        guard !Task.isCancelled, !busy, authorized else { return }
        busy = true
        refreshExitProtection()
        error = nil
        defer {
            busy = false
            if !Task.isCancelled { refreshExitProtection() }
        }
        do {
            if let avatar, uploadedAvatarID == nil {
                uploadedAvatarID = try await uploadAvatar(avatar)
            }
            try await draft.submit(
                to: store, chatID: info.id, avatarImageID: uploadedAvatarID,
                authorized: { authorized },
                onSuccess: {
                    saved = true
                    exitGuard.unregister(owner: exitOwner)
                    onSaved()
                    onBack()
                })
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = AppLanguage.localized("Couldn’t save group changes. Try again.")
        }
    }

    private func importAvatar(_ url: URL) async {
        guard !Task.isCancelled, !busy, authorized else { return }
        busy = true
        refreshExitProtection()
        error = nil
        defer {
            busy = false
            if !Task.isCancelled { refreshExitProtection() }
        }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let imported = try await OutgoingImageProcessor(directory: directory).importImage(
                from: url, directory: directory, position: 0)
            guard imported.mimeType.hasPrefix("image/") else {
                throw OutgoingImageError.unsupportedImage
            }
            guard authorized, !Task.isCancelled else { return }
            uploadedAvatarID = nil
            avatar = imported
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = AppLanguage.localized("Couldn’t open this image. Choose another photo.")
        }
    }

    private func uploadAvatar(_ avatar: LocalOutgoingAttachment) async throws -> String {
        uploadingAvatar = true
        progress = 0
        defer { uploadingAvatar = false }
        let allocation = try await store.groupAvatarUpload(
            chatID: info.id, filename: avatar.fileName,
            contentType: avatar.mimeType, size: avatar.byteCount, width: avatar.width,
            height: avatar.height)
        guard authorized, !Task.isCancelled else { throw CancellationError() }
        try await OutgoingAttachmentUploader(directory: directory).upload(
            file: URL(fileURLWithPath: avatar.sourcePath),
            allocation: .init(
                attachmentId: allocation.imageId, uploadURL: allocation.uploadUrl,
                headers: allocation.uploadHeaders)
        ) { value in
            Task { @MainActor in
                guard authorized, !Task.isCancelled else { return }
                progress = value
            }
        }
        try Task.checkCancellation()
        return allocation.imageId
    }
}
