import SwiftUI

private struct SettingsUsesSplitLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var settingsUsesSplitLayout: Bool {
        get { self[SettingsUsesSplitLayoutKey.self] }
        set { self[SettingsUsesSplitLayoutKey.self] = newValue }
    }
}

extension View {
    func settingsEditorControls(
        title: LocalizedStringKey,
        isDirty: Bool,
        canSave: Bool,
        isSaving: Bool,
        accountID: Int32?,
        onSave: @escaping () -> Void,
        onRevert: @escaping () -> Void,
        onFinish: @escaping () -> Void
    ) -> some View {
        modifier(
            SettingsEditorControls(
                title: title, isDirty: isDirty, canSave: canSave, isSaving: isSaving,
                accountID: accountID, onSave: onSave, onRevert: onRevert, onFinish: onFinish))
    }
}

private struct SettingsEditorControls: ViewModifier {
    let title: LocalizedStringKey
    let isDirty: Bool
    let canSave: Bool
    let isSaving: Bool
    let accountID: Int32?
    let onSave: () -> Void
    let onRevert: () -> Void
    let onFinish: () -> Void
    @Environment(\.settingsUsesSplitLayout) private var usesSplitLayout
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.voicePlaybackHeaderRoute) private var voiceHeaderRoute
    @State private var showSaving = false
    @StateObject private var exitGuard = FormExitGuard()
    @State private var exitOwner = UUID()

    private struct ExitState: Equatable {
        let isDirty: Bool
        let isSaving: Bool
        let accountID: Int32?
    }

    private var exitState: ExitState {
        ExitState(isDirty: isDirty, isSaving: isSaving, accountID: accountID)
    }

    private var canCommit: Bool { isDirty && canSave && !isSaving }

    func body(content: Content) -> some View {
        Group {
            if usesSplitLayout {
                VStack(spacing: 0) {
                    splitHeader
                    content
                        .disabled(isSaving)
                        .voicePlaybackHeader()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #if os(macOS)
                        // The macOS reference keeps commit controls out of the title toolbar.
                        if isDirty { macSaveBar }
                    #endif
                }
                .background(colorScheme == .dark ? Color(white: 0.11) : Color.white)
            } else {
                content.disabled(isSaving).voicePlaybackHeader()
            }
        }
        .environment(
            \.voicePlaybackHeaderRoute,
            voiceHeaderRoute?.guarded { action in
                updateExitGuard()
                exitGuard.requestExit(action)
            }
        )
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(usesSplitLayout ? .hidden : .visible, for: .navigationBar)
            // SwiftUI has no native Back/swipe veto; only phone navigation needs the bridge.
            .background {
                if !usesSplitLayout {
                    SettingsEditorNavigationGuard(
                        blocksBack: isDirty || isSaving, onBackAttempt: requestDismiss
                    )
                    .frame(width: 0, height: 0)
                }
            }
        #endif
        .toolbar {
            if !usesSplitLayout {
                #if os(macOS)
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back", action: requestDismiss)
                            .disabled(isSaving)
                            .keyboardShortcut(.cancelAction)
                    }
                #endif
                ToolbarItem(placement: .confirmationAction) {
                    saveButton
                }
            }
        }
        .interactiveDismissDisabled(isDirty || isSaving)
        .preference(key: SettingsEditorExitProtectionKey.self, value: isDirty || isSaving)
        .formDiscardConfirmation(exitGuard)
        .task(id: isSaving) {
            showSaving = false
            guard isSaving else { return }
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { showSaving = true }
        }
        .onChange(of: exitState, initial: true) { _, _ in
            updateExitGuard()
        }
    }

    private var splitHeader: some View {
        HStack(spacing: 8) {
            Text(title)
                #if os(macOS)
                    .font(.system(size: 17, weight: .bold))
                #else
                    .font(.system(size: 20, weight: .bold))
                #endif
                .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
                // iPad keeps Save visible even when clean, unlike the macOS dirty-only footer.
                saveButton
            #endif
        }
        .padding(.leading, 28)
        .padding(.trailing, 20)
        #if os(macOS)
            .frame(minHeight: 56)
        #else
            .frame(minHeight: 64)
        #endif
    }

    private var saveButton: some View {
        Button(action: onSave) {
            saveLabel
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isDirty ? Color.white : Color.secondary)
                .padding(.horizontal, 18)
                .frame(minHeight: 36)
                .background(
                    isDirty ? Color.blue : Color.primary.opacity(0.06),
                    in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canCommit)
    }

    private var saveLabel: some View {
        Text("Save")
            .opacity(isSaving && showSaving ? 0 : 1)
            .overlay {
                if isSaving && showSaving {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .accessibilityLabel("Saving…")
                }
            }
    }

    #if os(macOS)
        private var macSaveBar: some View {
            HStack(spacing: 8) {
                Text("Unsaved changes")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Revert", action: onRevert)
                    .disabled(isSaving)
                Button(action: onSave) {
                    saveLabel
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(!canCommit)
            }
            .controlSize(.regular)
            .padding(.leading, 28)
            .padding(.trailing, 20)
            .frame(height: 52)
            .background(Color.primary.opacity(0.025))
            .overlay(alignment: .top) { Divider() }
        }
    #endif

    private func updateExitGuard() {
        exitGuard.update(
            owner: exitOwner, isDirty: isDirty, isSubmitting: isSaving,
            accountID: accountID, sessionRevision: 0)
    }

    private func requestDismiss() {
        // Synchronize before deciding, even if SwiftUI has not delivered onChange yet.
        updateExitGuard()
        exitGuard.requestExit(onFinish)
    }
}
