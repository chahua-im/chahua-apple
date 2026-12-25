import ChahuaAPI
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
    import UIKit
#endif

/// The caller supplies a modal-local caption draft and transfers it on dismissal.
struct ComposerAttachmentDialog: View {
    @Binding var text: String
    let attachments: [LocalOutgoingAttachment]
    let progress: [String: Double]
    let compressionEnabled: Bool
    let isEnabled: Bool
    let canSend: Bool
    let isAcquiring: Bool
    let attachmentError: String?
    let onCompositionChanged: ((Bool) -> Void)?
    let onRemove: (String) -> Void
    let onRetry: (String) -> Void
    let onCompressionChanged: (Bool) -> Void
    let onReorder: ([String]) -> Void
    let onImportProviders: ([NSItemProvider]) -> Void
    let onTakePhoto: () -> Void
    let onSubmit: () async -> Bool
    let onCancel: () async throws -> Void
    nonisolated var onSearchMembers: ComposerMemberSearch? = nil
    var canMentionEveryone = false
    var everyoneName: String? = nil
    var mentionNames: Binding<[Int32: String]> = .constant([:])
    var mentionTimeline: ConversationTimelineModel?
    var mentionRevision = 0
    var replySenderID: Int32?
    var isEditing = false
    var allowsCaption = true
    var allowsPhotos = true
    var onEscapeEdit: (() -> Void)? = nil
    var editExitGuard: FormExitGuard? = nil
    var linkPreviews: DraftLinkPreviewState? = nil
    @State private var showsLinkManagement = false
    @State private var linkManagementStoleFocus = false

    @Environment(\.dismiss) private var dismiss
    @StateObject private var input = ComposerInputState()
    private var captionDraft: Binding<String> {
        input.committedDraft($text) { [text = $text, mentionNames] value, names in
            mentionNames.wrappedValue = names
            text.wrappedValue = value
        }
    }
    @FocusState private var isCaptionFocused: Bool
    #if os(macOS)
        @FocusState private var isHeaderFocused: Bool
    #endif
    @State private var isSubmitting = false
    @State private var isCancelling = false
    @State private var cancellationError: String?
    @State private var sendFailed = false
    @State private var lengthPrompt: MessageTextPolicy.Prompt?
    @State private var isMediaDropTargeted = false
    #if os(iOS)
        @State private var keyboardOverlap: CGFloat = 0
    #endif

    private var canInteract: Bool { isEnabled && !isAcquiring && !isSubmitting && !isCancelling }
    private var canEditCaption: Bool {
        allowsCaption && isEnabled && !isSubmitting && !isCancelling
    }
    private var canSubmit: Bool {
        canInteract && canSend
            && (!attachments.isEmpty
                || (isEditing && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
    }

    private var hasMediaOptions: Bool {
        #if os(iOS)
            allowsPhotos || !attachments.isEmpty
        #else
            !attachments.isEmpty
        #endif
    }
    private var editorText: Binding<String> {
        Binding(get: { input.editorText ?? text }, set: { input.receiveEditorText($0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .fixedSize(horizontal: false, vertical: true)
            VoicePlaybackHeaderRow(isEnabled: !showsLinkManagement)
            GeometryReader { geometry in
                Group {
                    if attachments.isEmpty {
                        ContentUnavailableView(
                            "No attachments", systemImage: "photo.on.rectangle",
                            description: Text(
                                "Drop attachments here or close to choose more. Your caption will be kept."
                            ))
                    } else {
                        ComposerMediaGallery(
                            attachments: attachments, progress: progress, isEnabled: canInteract,
                            onRemove: { id in changeAttachments { onRemove(id) } },
                            onRetry: { id in changeAttachments { onRetry(id) } },
                            onReorder: { ids in changeAttachments { onReorder(ids) } }
                        )
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
            }
            .padding(.horizontal, 12)
            // Reserve the caption, suggestions and Send at their ideal height;
            // the media viewport gives up space as the keyboard or IME grows.
            VStack(spacing: 4) {
                if isAcquiring {
                    ProgressView("Updating attachments…").controlSize(.small)
                }
                if sendFailed {
                    Text(
                        isEditing
                            ? "Couldn’t save your changes. Your edit is still here."
                            : "Couldn’t send. Your caption and attachments are still here. Retry when local storage is available."
                    )
                    .font(.callout).foregroundStyle(.red)
                    .lineLimit(2)
                }
                if let attachmentError {
                    Text(attachmentError).font(.callout).foregroundStyle(.red)
                        .lineLimit(2)
                }
                if allowsCaption {
                    ComposerMentionSuggestions(
                        input: input, isEnabled: canEditCaption,
                        canMentionEveryone: canMentionEveryone, timeline: mentionTimeline,
                        revision: mentionRevision, replySenderID: replySenderID,
                        search: onSearchMembers
                    )
                    if let linkPreviews {
                        DraftLinkPreviewControls(
                            state: linkPreviews, isEnabled: canEditCaption,
                            onOpen: openLinkManagement)
                    }
                }
                captionBar
            }
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            .background(.regularMaterial)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
            .padding(.bottom, keyboardOverlap)
            // Measure outside the padding so reserving overlap cannot move the probe
            // and feed the same keyboard space back into the next layout pass.
            .background {
                ComposerKeyboardAvoidance { keyboardOverlap = $0 }
            }
        #endif
        .buttonStyle(.plain)
        .background(.regularMaterial)
        #if os(macOS)
            .frame(width: 440, height: attachments.count > 1 ? 560 : 540)
            // Give initial keyboard focus to the inert title, not Cancel or the
            // caption; neither an accidental discard nor a visible ring belongs here.
            .defaultFocus($isHeaderFocused, true)
        #endif
        .contentShape(Rectangle())
        .onDrop(
            of: [.item, .fileURL], isTargeted: $isMediaDropTargeted, perform: importDrop
        )
        #if os(macOS)
            .onPasteCommand(of: [.data, .fileURL]) { _ = importDrop($0) }
        #endif
        .overlay {
            if isMediaDropTargeted && canInteract {
                RoundedRectangle(cornerRadius: 28)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(3)
                    .allowsHitTesting(false)
            }
        }
        .modifier(ImageDetailPresentation())
        .presentationDetents([.large])
        .presentationCornerRadius(28)
        .interactiveDismissDisabled()
        .messageLengthConfirmation($lengthPrompt, editing: isEditing) { prompt, _ in
            guard canSubmit, !input.isComposing, text == prompt.wireText else { return }
            submitCommittedCaption()
        }
        .onChange(of: attachments.map(\.id)) { _, _ in lengthPrompt = nil }
        .alert(
            "Couldn’t discard attachments",
            isPresented: Binding(
                get: { cancellationError != nil },
                set: { if !$0 { cancellationError = nil } }
            )
        ) {
            Button("OK") { cancellationError = nil }
        } message: {
            Text("Your caption and attachments are still here. \(cancellationError ?? "")")
        }
        .onAppear {
            input.setMentionNames(mentionNames.wrappedValue)
            input.receiveExternalText(text, everyoneName: everyoneName)
        }
        .onChange(of: text) { _, value in
            if lengthPrompt?.wireText != value { lengthPrompt = nil }
            input.receiveExternalText(value, everyoneName: everyoneName)
        }
        .onChange(of: everyoneName) { _, name in input.receiveExternalText(text, everyoneName: name)
        }
        .onKeyPress(.escape) {
            guard isEditing, !input.isComposing, !isSubmitting else { return .ignored }
            input.settleNativeInput()
            onEscapeEdit?()
            return .handled
        }
        .modifier(ComposerEditDiscardConfirmation(exitGuard: editExitGuard))
        .sheet(
            isPresented: $showsLinkManagement,
            onDismiss: {
                if linkManagementStoleFocus && canEditCaption { isCaptionFocused = true }
                linkManagementStoleFocus = false
            }
        ) {
            if let linkPreviews {
                DraftLinkPreviewManagement(state: linkPreviews)
                    .voicePlaybackCover { showsLinkManagement = false }
            }
        }
        .onDisappear { input.settleNativeInput() }
    }

    private var header: some View {
        HStack {
            CircularHeaderButton(systemImage: "xmark", action: cancel)
                .accessibilityLabel(isEditing ? LocalizedStringKey("Close attachments") : "Cancel")
                .disabled(isAcquiring || isSubmitting || isCancelling)
            Spacer()
            Text("\(attachments.count) Attachments")
                .font(.headline)
                .accessibilityLabel("\(attachments.count) attachments")
                #if os(macOS)
                    .focusable()
                    .focusEffectDisabled()
                    .focused($isHeaderFocused)
                #endif
            Spacer()
            #if os(iOS)
                if isCaptionFocused {
                    CircularHeaderButton(
                        systemImage: "keyboard.chevron.compact.down", action: dismissKeyboard
                    )
                    .disabled(isSubmitting || isCancelling)
                    .accessibilityLabel("Hide keyboard")
                }
            #endif
            CircularHeaderMenu {
                #if os(iOS)
                    if allowsPhotos {
                        Button("Take Photo", systemImage: "camera") {
                            dismissKeyboard()
                            guard !input.isComposing else { return }
                            onTakePhoto()
                        }
                    }
                #endif
                if attachments.contains(where: { !$0.isFile && $0.mimeType.hasPrefix("image/") }) {
                    Toggle(
                        "Compress images",
                        isOn: Binding(
                            get: { compressionEnabled },
                            set: { enabled in changeAttachments { onCompressionChanged(enabled) } }
                        ))
                }
                if attachments.contains(where: { $0.isFile || $0.mimeType.hasPrefix("video/") }) {
                    Text("Files and videos are sent in original quality.")
                }
            }
            .disabled(!canInteract || !hasMediaOptions)
            .accessibilityLabel("Media options")
        }
        .padding(12)
    }

    private var captionBar: some View {
        AttachmentCaptionBar(canSend: canSubmit, isEditing: isEditing, onSend: submit) {
            if allowsCaption {
                captionEditor
            } else {
                Text("Files are sent without a caption.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var captionEditor: some View {
        #if os(macOS)
            ComposerTextInput(
                input: input, draft: captionDraft, isEnabled: canEditCaption,
                onCompositionChanged: onCompositionChanged, onSubmit: keyboardSubmit,
                onPasteMedia: canInteract ? { _ = importDrop($0) } : nil
            )
            .overlay(alignment: .topLeading) {
                if !input.isComposing && (input.editorText ?? text).isEmpty {
                    Text("Add a caption…")
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        #else
            TextField("Add a caption…", text: editorText, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...3)
                .disabled(!canEditCaption)
                .focused($isCaptionFocused)
                .onSubmit(keyboardSubmit)
                .modifier(ComposerFormattingShortcuts(input: input))
                .onKeyPress(keys: [.return]) { press in
                    guard press.modifiers.isEmpty, !input.isComposing,
                        case .committed = input.nativeInput?.snapshot()
                    else { return .ignored }
                    keyboardSubmit()
                    return .handled
                }
                .onKeyPress(keys: [.tab]) { press in
                    guard press.modifiers.isEmpty else { return .ignored }
                    return mentionKey(.accept)
                }
                .onKeyPress(.upArrow) { mentionKey(.up) }
                .onKeyPress(.downArrow) { mentionKey(.down) }
                .onKeyPress(.escape) { mentionKey(.dismiss) }
                .background(
                    ComposerInputBridge(
                        input: input, draft: captionDraft, isFocused: isCaptionFocused,
                        isEnabled: canEditCaption,
                        onCompositionChanged: onCompositionChanged, onSubmit: keyboardSubmit,
                        onPasteImages: canInteract ? { _ = importDrop($0) } : nil
                    )
                    .accessibilityHidden(true)
                )
                .accessibilityLabel("Caption")
        #endif
    }

    private func openLinkManagement() {
        input.settleNativeInput()
        guard !input.isComposing else { return }
        linkManagementStoleFocus = isCaptionFocused
        isCaptionFocused = false
        showsLinkManagement = true
    }

    private func changeAttachments(_ operation: () -> Void) {
        guard canInteract else { return }
        input.settleNativeInput()
        guard !input.isComposing else { return }
        operation()
    }

    private func importDrop(_ providers: [NSItemProvider]) -> Bool {
        guard canInteract else { return false }
        let mediaProviders = providers.filter { provider in
            !provider.hasItemConformingToTypeIdentifier(
                ComposerMediaGallery.slotDragType.identifier)
                && ComposerPastePolicy.supports(provider)
        }
        guard !mediaProviders.isEmpty else { return false }
        input.settleNativeInput()
        // A drop must not detach or replace the editor while it owns marked text.
        guard !input.isComposing else { return false }
        onImportProviders(mediaProviders)
        return true
    }

    #if os(iOS)
        private func dismissKeyboard() {
            input.settleNativeInput()
            // FocusState applies on the next view update. Native resignation is
            // synchronous, so IME commits reach the draft before an awaited abort.
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            isCaptionFocused = false
            input.settleNativeInput()
        }
    #endif

    private func cancel() {
        guard !isAcquiring, !isSubmitting, !isCancelling else { return }
        #if os(iOS)
            dismissKeyboard()
        #else
            input.settleNativeInput()
        #endif
        guard !input.isComposing else { return }
        if isEditing {
            dismiss()
            return
        }
        isCancelling = true
        cancellationError = nil
        Task {
            do {
                try await onCancel()
                dismiss()
            } catch {
                cancellationError = error.localizedDescription
            }
            isCancelling = false
        }
    }

    private func mentionKey(_ key: ComposerMentionKey) -> KeyPress.Result {
        guard !input.isComposing else { return .ignored }
        return input.onMentionKey?(key) == true ? .handled : .ignored
    }

    private func keyboardSubmit() {
        guard !input.isComposing else { return }
        if input.onMentionKey?(.accept) == true { return }
        guard canSubmit, input.prepareSubmission(allowEmptyUnfocused: true) else { return }
        sendCommittedCaption()
    }

    private func submit() {
        guard canSubmit,
            !allowsCaption || input.prepareExplicitSubmission(allowEmptyUnfocused: true)
        else { return }
        sendCommittedCaption()
    }

    private func sendCommittedCaption() {
        _ = input.onMentionKey?(.dismiss)
        guard lengthPrompt == nil else { return }
        if let prompt = MessageTextPolicy.Prompt(text: text) {
            lengthPrompt = prompt
            return
        }
        submitCommittedCaption()
    }

    private func submitCommittedCaption() {
        isSubmitting = true
        sendFailed = false
        Task {
            let sent = await onSubmit()
            isSubmitting = false
            if sent {
                dismiss()
            } else {
                sendFailed = true
                isCaptionFocused = allowsCaption
            }
        }
    }
}

struct ComposerEditDiscardConfirmation: ViewModifier {
    let exitGuard: FormExitGuard?

    @ViewBuilder func body(content: Content) -> some View {
        if let exitGuard {
            content.formDiscardConfirmation(exitGuard)
        } else {
            content
        }
    }
}
