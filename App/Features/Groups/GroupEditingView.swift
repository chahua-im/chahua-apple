import ChahuaAPI
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct GroupEditingView: View {
    @ObservedObject var store: ChatStore
    @ObservedObject var exitGuard: FormExitGuard
    let exitOwner: UUID
    let info: GroupInfoResponse
    let onBack: () -> Void
    @State private var name: String
    @State private var description: String
    @State private var savedName: String
    @State private var savedDescription: String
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
        onBack: @escaping () -> Void
    ) {
        self.store = store
        self.exitGuard = exitGuard
        self.exitOwner = exitOwner
        self.info = info
        self.onBack = onBack
        _accountUID = State(initialValue: store.currentUserProfile?.uid)
        _sessionRevision = State(initialValue: store.sessionRevision)
        _directory = State(
            initialValue: FileManager.default.temporaryDirectory.appendingPathComponent(
                "group-avatar-\(UUID().uuidString)", isDirectory: true))
        _name = State(initialValue: info.name ?? "")
        _description = State(initialValue: info.description ?? "")
        _savedName = State(initialValue: info.name ?? "")
        _savedDescription = State(initialValue: info.description ?? "")
    }

    var body: some View {
        Form {
            Section("Group name") {
                TextField("Name", text: $name)
                Button("Save name") {
                    task = Task {
                        await save(
                            .init(name: name.trimmingCharacters(in: .whitespacesAndNewlines)))
                    }
                }
                .disabled(
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || name == savedName)
            }
            Section("Description") {
                TextEditor(text: $description).frame(minHeight: 100)
                Button("Save description") {
                    task = Task { await save(.init(description: description)) }
                }
                .disabled(description == savedDescription)
                Text("An empty description clears the existing description.").font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Avatar") {
                Button("Choose image…") { selectingAvatar = true }
                if let avatar {
                    Text(avatar.fileName)
                    Button("Upload avatar") { task = Task { await uploadAvatar(avatar) } }
                }
                if uploadingAvatar { ProgressView(value: progress) }
            }
            if busy { ProgressView() }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .disabled(busy || !authorized)
        .navigationTitle("Edit Group")
        .formBackProtection(exitGuard, onBack: onBack)
        .fileImporter(isPresented: $selectingAvatar, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url):
                task = Task { await importAvatar(url) }
            case .failure(let error): self.error = error.localizedDescription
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

    private var authorized: Bool {
        guard let current = store.groupInfoByChatID[info.id] else { return false }
        return !accessRevoked && accountUID != nil
            && accountUID == store.currentUserProfile?.uid
            && sessionRevision == store.sessionRevision
            && current.kind == .group && current.myRole == .admin
    }

    private var isDirty: Bool {
        name != savedName || description != savedDescription || avatar != nil
    }

    private func refreshExitProtection() {
        guard authorized else {
            exitGuard.unregister(owner: exitOwner)
            return
        }
        exitGuard.update(
            owner: exitOwner, isDirty: isDirty, isSubmitting: busy,
            accountID: accountUID, sessionRevision: sessionRevision)
    }

    private func save(_ body: UpdateGroupBody) async {
        guard !Task.isCancelled, !busy, authorized else { return }
        busy = true
        refreshExitProtection()
        error = nil
        defer {
            busy = false
            if !Task.isCancelled { refreshExitProtection() }
        }
        do {
            let updated = try await store.updateGroup(chatID: info.id, body: body)
            guard authorized, !Task.isCancelled else { return }
            if body.name != nil {
                savedName = updated.name ?? ""
                name = savedName
            }
            if body.description != nil {
                savedDescription = updated.description ?? ""
                description = savedDescription
            }
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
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
            avatar = imported
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func uploadAvatar(_ avatar: LocalOutgoingAttachment) async {
        guard !Task.isCancelled, !busy, authorized else { return }
        busy = true
        refreshExitProtection()
        uploadingAvatar = true
        error = nil
        progress = 0
        defer {
            busy = false
            uploadingAvatar = false
            if !Task.isCancelled { refreshExitProtection() }
        }
        do {
            let allocation = try await store.groupAvatarUpload(
                chatID: info.id, filename: avatar.fileName,
                contentType: avatar.mimeType, size: avatar.byteCount, width: avatar.width,
                height: avatar.height)
            guard authorized, !Task.isCancelled else { return }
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
            guard authorized else { return }
            _ = try await store.updateGroup(
                chatID: info.id, body: .init(avatarImageId: allocation.imageId))
            guard authorized, !Task.isCancelled else { return }
            self.avatar = nil
        } catch is CancellationError {} catch {
            guard authorized, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}
