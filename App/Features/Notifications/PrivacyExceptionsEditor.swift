import ChahuaAPI
import SwiftUI

/// Shared SwiftUI editor used by both platforms and both privacy policies.
struct PrivacyExceptionsEditor: View {
    @ObservedObject private var store: ChatStore
    @StateObject private var model: PrivacyExceptionsModel
    @State private var pickerOpen = false
    @State private var query = ""
    @State private var removing: MemberSummary?
    @State private var confirmsRemoval = false
    @State private var confirmationScope = ""
    @State private var confirmsClear = false

    init(store: ChatStore, kind: PrivacyExceptionKind) {
        self.store = store
        _model = StateObject(wrappedValue: PrivacyExceptionsModel(store: store, kind: kind))
    }

    private var accountScope: String {
        "\(store.currentUserProfile?.uid ?? 0)-\(store.sessionRevision)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button {
                query = ""
                pickerOpen = true
            } label: {
                Label("Add exception", systemImage: "plus")
            }
            .disabled(model.rows == nil || model.isSaving || model.isLoading || model.loadFailed)

            if model.isLoading { ProgressView("Loading exceptions…") }
            if model.loadFailed {
                Text("Failed to load exceptions.").foregroundStyle(.secondary)
                Button("Retry") { Task { await model.load() } }
                    .disabled(model.isSaving || model.isLoading)
            }
            if let rows = model.rows {
                if rows.isEmpty {
                    Text("No privacy exceptions.").foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.user.username ?? String(row.id))
                            Text(
                                row.share
                                    ? LocalizedStringKey("Share with this friend")
                                    : LocalizedStringKey("Hide from this friend")
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu {
                            Button("Share with this friend") {
                                model.save(user: row.user, share: true)
                            }
                            Button("Hide from this friend") {
                                model.save(user: row.user, share: false)
                            }
                            Button("Remove", role: .destructive) {
                                confirmationScope = accountScope
                                removing = row.user
                                confirmsRemoval = true
                            }
                        } label: {
                            Label("Edit exception", systemImage: "ellipsis.circle")
                        }
                        .disabled(model.isSaving || model.isLoading)
                    }
                }
                if !rows.isEmpty {
                    Button("Clear exceptions", role: .destructive) {
                        confirmationScope = accountScope
                        confirmsClear = true
                    }
                    .disabled(model.isSaving || model.isLoading)
                }
            }
            mutationStatus
            Text(
                "Exceptions override your saved global setting. Removing an exception uses the global setting again. Sharing remains mutual."
            )
            .font(.footnote).foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .task(id: accountScope) { await model.load() }
        .onChange(of: accountScope) {
            pickerOpen = false
            removing = nil
            confirmsRemoval = false
            confirmsClear = false
            query = ""
        }
        .onDisappear { model.stop() }
        .confirmationDialog(
            "Remove exception?", isPresented: $confirmsRemoval, titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if confirmationScope == accountScope, let removing {
                    model.save(user: removing, share: nil)
                }
                removing = nil
            }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: {
            Text("This friend will use your saved global privacy setting.")
        }
        .confirmationDialog(
            "Clear all exceptions?", isPresented: $confirmsClear, titleVisibility: .visible
        ) {
            Button("Clear exceptions", role: .destructive) {
                guard confirmationScope == accountScope else { return }
                model.clear()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All friends in this list will use your saved global privacy setting.")
        }
        .sheet(isPresented: $pickerOpen) { friendPicker }
    }

    @ViewBuilder
    private var mutationStatus: some View {
        if model.isSaving { ProgressView("Saving…") }
        if model.saveFailed {
            HStack {
                Text("Save failed. Please try again.").foregroundStyle(.red)
                Button("Retry") { model.retrySave() }.disabled(model.isSaving)
            }
        }
    }

    private var candidates: [MemberSummary] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (model.friends ?? []).filter {
            search.isEmpty || ($0.username ?? "").localizedCaseInsensitiveContains(search)
                || String($0.uid).contains(search)
        }
    }

    private var friendPicker: some View {
        NavigationStack {
            List {
                if model.friendsLoading { ProgressView("Loading friends…") }
                if model.friendsFailed {
                    Text("Failed to load friends.").foregroundStyle(.secondary)
                    Button("Retry") { Task { await model.loadFriends() } }
                        .disabled(model.friendsLoading)
                }
                if model.friends != nil && candidates.isEmpty && !model.friendsLoading {
                    Text("No matching friends.").foregroundStyle(.secondary)
                }
                ForEach(candidates, id: \.uid) { user in
                    let added = model.rows?.contains { $0.id == user.uid } == true
                    HStack {
                        Text(user.username ?? String(user.uid))
                        Spacer()
                        if added {
                            Text("Exception added").foregroundStyle(.secondary)
                        } else {
                            Menu("Add exception") {
                                Button("Share with this friend") {
                                    model.save(user: user, share: true)
                                }
                                Button("Hide from this friend") {
                                    model.save(user: user, share: false)
                                }
                            }
                            .disabled(
                                model.isSaving || model.rows == nil || model.isLoading
                                    || model.loadFailed)
                        }
                    }
                }
                mutationStatus
            }
            .searchable(text: $query, prompt: "Search friends")
            .navigationTitle("Add exception")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { pickerOpen = false }.disabled(model.isSaving)
                }
            }
            .task(id: accountScope) { await model.loadFriends() }
        }
        .interactiveDismissDisabled(model.isSaving)
        .frame(minWidth: 300, minHeight: 360)
    }
}
