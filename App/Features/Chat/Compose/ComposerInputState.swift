import ChahuaMarkdown
import Combine
import CoreFoundation
import SwiftUI

/// The native editor owns editing, selection, undo, and IME. The draft binding
/// contains only committed wire text; editorText is its visible representation.
@MainActor
final class ComposerInputState: ObservableObject {
    @Published private(set) var editorText: String?
    @Published private(set) var isComposing = false
    @Published private(set) var mentionQuery: ComposerMentionQuery?
    var onMentionKey: ((ComposerMentionKey) -> Bool)?
    weak var nativeInput: (any ComposerNativeInput)? {
        didSet {
            if oldValue !== nativeInput { attachmentRevision &+= 1 }
        }
    }
    private(set) var mentionText = NSAttributedString(string: "")

    private(set) var mentionNames: [Int32: String] = [:]
    var hasMarkedMentionInput: Bool { hasPendingComposition || nativeInput?.markedRange != nil }
    private var everyoneName: String?
    private var needsEveryoneRefresh = false
    private var draft: Binding<String>?
    private var compositionChanged: ((Bool) -> Void)?
    private var hasPendingEdit = false
    private var settlementObserver: CFRunLoopObserver?
    private var endingSnapshot: ComposerInputSnapshot?
    private var endingMentionText: NSAttributedString?
    // An editing-end notification can be sent synchronously while SwiftUI is
    // reconciling a representable's focus. Keep its query dismissal and IME
    // gate private until the existing run-loop settlement boundary publishes
    // the settled native snapshot.
    private var mentionQueryToClearAfterEditingEnd: ComposerMentionQuery?
    private var hasPendingComposition = false
    private var attachmentRevision = 0

    func configure(draft: Binding<String>, onCompositionChanged: ((Bool) -> Void)?) {
        attachmentRevision &+= 1
        self.draft = draft
        compositionChanged = onCompositionChanged
    }

    func receiveExternalText(
        _ text: String, everyoneName: String? = nil, restoringNames: [Int32: String]? = nil
    ) {
        if self.everyoneName != everyoneName {
            self.everyoneName = everyoneName
            needsEveryoneRefresh = true
        }
        // Restoration must not replace an in-flight user edit. A binding echo of
        // our own commit must not recreate spans or erase the native undo stack.
        guard !isComposing, !hasPendingComposition, !hasPendingEdit else { return }
        // A draft and a message edit can have byte-identical wire text but
        // different labels. A scope switch is not a binding echo.
        if let restoringNames {
            mentionNames = restoringNames
        } else if editorText != nil, ComposerMentionText.wireText(mentionText) == text {
            guard needsEveryoneRefresh else { return }
            guard text.contains(EveryoneMention.token) else {
                needsEveryoneRefresh = false
                return
            }
            // Cosmetic changes cannot move ranges owned by a live native undo stack.
            guard nativeInput?.canHydrateMentionLabels != false else { return }
        }
        if text.isEmpty { mentionNames.removeAll() }
        needsEveryoneRefresh = false
        mentionText = ComposerMentionText.expand(
            text, names: mentionNames, everyoneName: everyoneName)
        editorText = mentionText.string
        nativeInput?.installMentionText(mentionText)
        refreshMentionQuery()
    }

    /// Publish text and the corresponding labels in the same draft revision.
    func committedDraft(
        _ draft: Binding<String>, onCommit: ((String, [Int32: String]) -> Void)?
    ) -> Binding<String> {
        guard let onCommit else { return draft }
        return Binding(
            get: { draft.wrappedValue },
            set: { [weak self] text in
                guard let self else { return }
                onCommit(text, self.mentionNames)
            })
    }

    func setMentionNames(_ names: [Int32: String]) {
        mentionNames.merge(names.filter { !$0.value.isEmpty }, uniquingKeysWith: { _, new in new })
        hydrateMentionNames()
    }

    private func hydrateMentionNames() {
        guard !isComposing, !hasPendingComposition, !hasPendingEdit,
            nativeInput?.canHydrateMentionLabels != false
        else { return }
        var hydrated: NSMutableAttributedString?
        for (span, range) in ComposerMentionText.spans(in: mentionText).reversed() {
            guard case .member(let uid) = span.target, let name = mentionNames[uid],
                span.text != "@" + name
            else { continue }
            if hydrated == nil {
                hydrated = NSMutableAttributedString(attributedString: mentionText)
            }
            hydrated?.replaceCharacters(
                in: range, with: ComposerMentionText.mention(span.target, label: name))
        }
        guard let hydrated else { return }
        mentionText = hydrated
        editorText = hydrated.string
        nativeInput?.installMentionText(hydrated)
        refreshMentionQuery()
    }

    func receiveEditorText(_ text: String) {
        // UIKit echoes the binding when focus/editability changes. An unchanged
        // value is not a pending user edit and must not block draft restoration.
        if editorText != text {
            editorText = text
            hasPendingEdit = true
        }
        nativeInputChanged()
    }

    func nativeInputChanged(isEdit: Bool = false) {
        hasPendingEdit = hasPendingEdit || isEdit
        // Focus/selection notifications can be emitted by representable updates.
        // Keep the IME submission gate synchronous, but publish at settlement.
        if case .marked = nativeInput?.snapshot() { hasPendingComposition = true }
        scheduleSettlement()
    }

    func nativeEditingBegan() {
        // A new native editor session supersedes a pending focus-loss state.
        mentionQueryToClearAfterEditingEnd = nil
        hasPendingComposition = false
    }

    func nativeEditingEnded(
        _ snapshot: ComposerInputSnapshot, visibleText: NSAttributedString? = nil
    ) {
        endingSnapshot = snapshot
        endingMentionText = visibleText ?? nativeInput?.attributedText
        if case .marked = snapshot {
            hasPendingComposition = true
        } else {
            mentionQueryToClearAfterEditingEnd = mentionQuery
        }
        scheduleSettlement()
    }

    func refreshMentionQuery() {
        // The end snapshot may still hold IME preedit while SwiftUI is
        // reconciling focus. Settlement publishes its composition state.
        guard !hasPendingComposition else { return }
        guard let nativeInput, let text = nativeInput.attributedText,
            var selection = nativeInput.selection
        else {
            if mentionQuery != nil { mentionQuery = nil }
            return
        }
        if let marked = nativeInput.markedRange {
            selection = NSRange(location: NSMaxRange(marked), length: 0)
        }
        let query = ComposerMentionText.query(in: text, selection: selection)
        if mentionQuery != query { mentionQuery = query }
    }

    func insertMention(
        _ target: ComposerMentionTarget, label: String, query: ComposerMentionQuery,
        hasName: Bool = true
    ) -> Bool {
        guard let nativeInput else { return false }
        // Only a deliberate tap/click can arrive here during preedit. Unmark
        // without publishing the intermediate text or consuming an IME Return.
        if let marked = nativeInput.markedRange {
            guard let text = nativeInput.attributedText,
                ComposerMentionText.query(
                    in: text, selection: .init(location: NSMaxRange(marked), length: 0)) == query,
                case .committed = nativeInput.commitMarkedText(),
                nativeInput.attributedText?.string == text.string
            else { return false }
        } else {
            refreshMentionQuery()
            guard !hasPendingComposition, mentionQuery == query else { return false }
        }
        guard let visible = nativeInput.attributedText else { return false }
        let replacement = ComposerMentionText.replacement(
            for: query.range, in: visible, target: target, label: label)
        guard
            nativeInput.replaceMention(
                in: replacement.range, with: replacement.text, caret: replacement.caret)
        else { return false }
        if case .member(let uid) = target { mentionNames[uid] = hasName ? label : nil }
        hasPendingEdit = true
        finishEditing(snapshot: nativeInput.snapshot())
        return true
    }

    func prepareSubmission(allowEmptyUnfocused: Bool = false) -> Bool {
        // Treat a marked editing-end snapshot as composing until settlement;
        // a candidate-confirmation Return must not send in that interval.
        guard !hasPendingComposition else { return false }
        var snapshot = nativeInput?.snapshot() ?? .unavailable
        if case .unavailable = snapshot { snapshot = endingSnapshot ?? .unavailable }
        if case .marked = snapshot {
            beginComposition()
            scheduleSettlement()
        }
        // A candidate-confirmation Return never sends, including Latin preedit
        // which unmarks without changing its string in this same transaction.
        if allowEmptyUnfocused, !isComposing, !hasPendingEdit,
            (editorText ?? draft?.wrappedValue ?? "").isEmpty, case .unavailable = snapshot
        {
            return true
        }
        guard !isComposing, case .committed = snapshot else { return false }
        hasPendingEdit = true
        finishEditing(snapshot: snapshot)
        return true
    }

    func prepareExplicitSubmission(allowEmptyUnfocused: Bool = false) -> Bool {
        // The button is an explicit commit, not an input-method Return. Unmark
        // accepts the visible preedit; never synthesize a key or select a candidate.
        var snapshot = nativeInput?.commitMarkedText() ?? .unavailable
        if case .unavailable = snapshot {
            snapshot = endingSnapshot ?? .unavailable
            if case .marked = snapshot, let endingMentionText {
                // Focus loss may already have relinquished the shared editor.
                // Only this transaction's owned visible snapshot may be committed.
                snapshot = .committed(ComposerMentionText.wireText(endingMentionText))
            }
        }
        // An unfocused editor may have no snapshot. The settled draft remains
        // authoritative, but pending edits or IME preedit must never fall back to it.
        if !isComposing, !hasPendingComposition, !hasPendingEdit,
            case .unavailable = snapshot, let text = draft?.wrappedValue,
            !text.isEmpty || allowEmptyUnfocused
        {
            return true
        }
        guard case .committed = snapshot else { return false }
        hasPendingEdit = true
        finishEditing(snapshot: snapshot)
        return true
    }

    /// An explicit edit action commits visible preedit before replacing the binding.
    func prepareForEditing() -> Bool {
        let snapshot = nativeInput?.snapshot() ?? endingSnapshot ?? .unavailable
        if case .marked = snapshot {
            guard prepareExplicitSubmission(allowEmptyUnfocused: true) else { return false }
        }
        settleNativeInput()
        return !isComposing
    }

    private func beginComposition() {
        hasPendingComposition = false
        refreshMentionQuery()
        guard !isComposing else { return }
        isComposing = true
        compositionChanged?(true)
    }

    private func scheduleSettlement() {
        guard settlementObserver == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
        ) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.settleNativeInput() }
        }
        settlementObserver = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func settleNativeInput() {
        var snapshot = nativeInput?.snapshot() ?? .unavailable
        if case .unavailable = snapshot { snapshot = endingSnapshot ?? .unavailable }
        if case .marked = snapshot {
            beginComposition()
            return
        }
        finishEditing(snapshot: snapshot)
        if let query = mentionQueryToClearAfterEditingEnd, mentionQuery == query {
            mentionQuery = nil
        }
        mentionQueryToClearAfterEditingEnd = nil
    }

    func detach(finalSnapshot: ComposerInputSnapshot? = nil) {
        var snapshot = finalSnapshot ?? .unavailable
        if case .unavailable = snapshot { snapshot = endingSnapshot ?? .unavailable }
        finishEditing(snapshot: snapshot)
        mentionQuery = nil
    }

    func detachAfterViewUpdate(
        from source: any ComposerNativeInput, finalSnapshot: ComposerInputSnapshot? = nil
    ) {
        guard nativeInput === source else { return }
        stopObserving()
        nativeInput = nil
        let revision = attachmentRevision
        // Retain the retiring state for this bounded handoff: its composition
        // callback must still release the parent's IME gate after view removal.
        DispatchQueue.main.async {
            guard self.attachmentRevision == revision, self.nativeInput == nil else { return }
            self.detach(finalSnapshot: finalSnapshot)
        }
    }

    private func finishEditing(snapshot: ComposerInputSnapshot) {
        let shouldPublish = hasPendingEdit || isComposing || hasPendingComposition
        let visible = nativeInput?.attributedText ?? endingMentionText
        hasPendingEdit = false
        hasPendingComposition = false
        endingSnapshot = nil
        endingMentionText = nil
        stopObserving()
        if shouldPublish, case .committed(let text) = snapshot {
            if let visible, ComposerMentionText.wireText(visible) == text {
                mentionText = visible
            } else {
                mentionText = ComposerMentionText.expand(
                    text, names: mentionNames, everyoneName: everyoneName)
            }
        } else if case .unavailable = snapshot, let text = draft?.wrappedValue {
            mentionText = ComposerMentionText.expand(
                text, names: mentionNames, everyoneName: everyoneName)
        } else if case .marked = snapshot, let text = draft?.wrappedValue {
            // An unresolved teardown must not persist preedit.
            mentionText = ComposerMentionText.expand(
                text, names: mentionNames, everyoneName: everyoneName)
        }
        if editorText != mentionText.string { editorText = mentionText.string }
        if shouldPublish, case .committed(let text) = snapshot, draft?.wrappedValue != text {
            draft?.wrappedValue = text
        }
        if isComposing {
            isComposing = false
            compositionChanged?(false)
        }
        if needsEveryoneRefresh {
            receiveExternalText(
                ComposerMentionText.wireText(mentionText), everyoneName: everyoneName)
        }
        hydrateMentionNames()
        refreshMentionQuery()
    }

    private func stopObserving() {
        if let settlementObserver { CFRunLoopObserverInvalidate(settlementObserver) }
        settlementObserver = nil
    }
}
