import ChahuaAPI
import SwiftUI

extension EnvironmentValues {
    @Entry var canCreateGroup = false
}

extension ChatStore {
    var canCreateGroup: Bool {
        guard let permissions = currentUserProfile?.permissions else { return false }
        return permissions.contains("permission.all") || permissions.contains("chat.create")
    }
}

struct CreateGroupView: View {
    @ObservedObject var store: ChatStore
    @ObservedObject var exitGuard: FormExitGuard
    let onCancel: () -> Void
    let onOpenChat: (ChatListItem) -> Void
    @State private var name = ""
    @State private var busy = false
    @State private var completed = false
    @State private var error: LocalizedStringKey?
    @FocusState private var nameFocused: Bool
    @State private var exitOwner = UUID()
    private let accountUID: Int32?
    private let sessionRevision: Int

    init(
        store: ChatStore, exitGuard: FormExitGuard, onCancel: @escaping () -> Void,
        onOpenChat: @escaping (ChatListItem) -> Void
    ) {
        self.onCancel = onCancel
        self.store = store
        self.exitGuard = exitGuard
        self.onOpenChat = onOpenChat
        accountUID = store.currentUserProfile?.uid
        sessionRevision = store.sessionRevision
    }

    private var isCurrentSession: Bool {
        accountUID != nil && store.currentUserProfile?.uid == accountUID
            && store.sessionRevision == sessionRevision
    }

    private func updateProtection() {
        guard isCurrentSession else {
            exitGuard.unregister(owner: exitOwner)
            return
        }
        exitGuard.update(
            owner: exitOwner, isDirty: !completed && !name.isEmpty,
            isSubmitting: busy, accountID: accountUID, sessionRevision: sessionRevision)
    }

    private var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !busy && !completed && isCurrentSession && store.canCreateGroup
    }

    private var nameField: some View {
        TextField("", text: $name)
            .labelsHidden()
            .accessibilityLabel("Group name")
            .focused($nameFocused)
            .disabled(busy || completed || !isCurrentSession || !store.canCreateGroup)
            .onSubmit { submit() }
    }

    private var createButton: some View {
        Button(action: submit) {
            if busy { ProgressView().controlSize(.small) } else { Text("Create") }
        }
        .disabled(!canSubmit)
    }

    @ViewBuilder private var feedback: some View {
        if !store.canCreateGroup {
            Text(
                "You don’t have permission to create groups. You can still join with an invitation."
            )
            .foregroundStyle(.secondary)
        } else if let error {
            Text(error).foregroundStyle(ChahuaTheme.destructive)
        }
    }

    var body: some View {
        Group {
            #if os(macOS)
                // A macOS Form aligns its label column outside the field. Size this
                // single-field sheet to its content and keep both actions in the footer.
                VStack(alignment: .leading, spacing: 16) {
                    Text("Create group").font(.headline).frame(maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Group name").font(.subheadline).foregroundStyle(.secondary)
                        nameField.textFieldStyle(.roundedBorder)
                    }
                    feedback
                    Divider()
                    HStack {
                        Spacer()
                        Button("Cancel", action: onCancel).disabled(busy)
                        createButton.keyboardShortcut(.defaultAction)
                    }
                }
                .padding(20)
                .frame(width: 420)
                .fixedSize(horizontal: false, vertical: true)
            #else
                NavigationStack {
                    Form {
                        Section("Group name") { nameField }
                        feedback
                    }
                    .navigationTitle("Create group")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", action: onCancel).disabled(busy)
                        }
                        ToolbarItem(placement: .confirmationAction) { createButton }
                    }
                }
            #endif
        }
        .onAppear { nameFocused = true }
        .onChange(of: name) { _, _ in error = nil }
        .onChange(of: name.isEmpty, initial: true) { _, _ in updateProtection() }
        .onChange(of: busy) { _, _ in updateProtection() }
        .onChange(of: completed) { _, _ in updateProtection() }
        .onChange(of: store.sessionRevision) { _, _ in updateProtection() }
    }

    private func submit() {
        guard canSubmit else { return }
        Task { await create() }
    }

    private func create() async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSubmit else { return }
        busy = true
        updateProtection()
        error = nil
        defer {
            busy = false
            updateProtection()
        }
        do {
            let chat = try await store.createGroup(name: trimmed)
            guard isCurrentSession else { return }
            completed = true
            busy = false
            updateProtection()
            onOpenChat(chat)
        } catch is CancellationError {} catch {
            guard isCurrentSession else { return }
            switch error {
            case APIError.http(status: 403, body: _), APIError.invalidResponse(statusCode: 403):
                self.error =
                    "You don’t have permission to create groups. You can still join with an invitation."
            case APIError.http(status: 400, body: _), APIError.invalidResponse(statusCode: 400):
                self.error = "Check the group name and try again."
            default:
                self.error = "Couldn’t create the group. Please try again."
            }
        }
    }
}
