#if os(macOS)
    import AppKit
    import Combine
    import SwiftUI
    import XCTest
    @testable import chahua_apple

    @MainActor
    final class ComposerInputStateTests: XCTestCase {
        func testDeferredDetachCannotOverwriteAReplacementEditor() async throws {
            let original = NativeComposerHarness(text: "original")
            let replacement = NativeComposerHarness(text: "replacement")
            let input = original.input
            input.detachAfterViewUpdate(from: original, finalSnapshot: .committed("stale"))
            input.configure(
                draft: Binding(
                    get: { replacement.persisted }, set: { replacement.persisted = $0 }),
                onCompositionChanged: nil)
            input.nativeInput = replacement
            input.receiveExternalText("replacement")
            // A late teardown from the old marker must not even detach its new owner.
            input.detachAfterViewUpdate(from: original, finalSnapshot: .committed("older"))
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertTrue(input.nativeInput === replacement)
            XCTAssertEqual(input.editorText, "replacement")
            XCTAssertEqual(replacement.persisted, "replacement")
            input.detach()
        }

        func testNativeMarkedNotificationDefersPublicationButBlocksSubmission() {
            let harness = NativeComposerHarness(text: "draft ")
            defer { harness.input.detach() }
            var publications = 0
            let observation = harness.input.objectWillChange.sink { publications += 1 }
            defer { observation.cancel() }
            harness.mark("ni")
            XCTAssertEqual(publications, 0)
            XCTAssertFalse(harness.input.prepareSubmission())
            harness.input.settleNativeInput()
            XCTAssertTrue(harness.input.isComposing)
            XCTAssertEqual(harness.persisted, "draft ")
        }

        func testEditPreparationSettlesVisiblePreeditBeforeSwitchingBindings() {
            let harness = NativeComposerHarness(text: "normal ")
            defer { harness.input.detach() }
            harness.mark("ni")
            XCTAssertTrue(harness.input.prepareForEditing())
            XCTAssertEqual(harness.persisted, "normal ni")
            XCTAssertFalse(harness.input.isComposing)
            var edit = "pending"
            harness.input.configure(
                draft: Binding(get: { edit }, set: { edit = $0 }),
                onCompositionChanged: nil)
            harness.input.receiveExternalText(edit)
            XCTAssertEqual(harness.persisted, "normal ni")
            XCTAssertEqual(edit, "pending")
        }

        func testInlineFormattingPreservesEmojiEdgesWhitespaceAndParagraphs() {
            let source = NSAttributedString(string: "outside  😀 \n\n  你好😀  after")
            let selected = (source.string as NSString).range(of: "  😀 \n\n  你好😀  ")
            XCTAssertEqual(
                ComposerInlineFormat.bold.wrapping(source, selection: selected)?.string,
                "outside  **😀** \n\n  **你好😀**  after")
            XCTAssertNil(
                ComposerInlineFormat.italic.wrapping(
                    source, selection: NSRange(location: 0, length: 0)))
        }

        func testBindingBeforeMarkedRangeNeverPublishesIntermediateText() {
            let harness = NativeComposerHarness(text: "draft ")
            defer { harness.input.detach() }

            // SwiftUI's setter can run before the input method installs its mark.
            harness.input.receiveEditorText("draft ni")
            XCTAssertEqual(harness.persisted, "draft ")
            harness.mark("ni")
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.persisted, "draft ")
            XCTAssertEqual(harness.events, ["composing"])

            harness.editor.insertText(
                "你", replacementRange: NSRange(location: NSNotFound, length: 0))
            harness.input.receiveEditorText(harness.editor.string)
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.persisted, "draft 你")
            XCTAssertEqual(harness.events, ["composing", "write:draft 你", "committed"])
        }

        func testUnmarkWithoutBindingChangePublishesBeforeResumingPersistence() {
            let harness = NativeComposerHarness(text: "")
            defer { harness.input.detach() }
            harness.mark("你好")
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.persisted, "")

            let markedString = harness.editor.string
            harness.editor.unmarkText()
            XCTAssertEqual(harness.editor.string, markedString)
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.persisted, "你好")
            XCTAssertEqual(harness.events, ["composing", "write:你好", "committed"])
        }

        func testCanceledMarkedRangeAndUnresolvedTeardownKeepCommittedDraft() {
            let canceled = NativeComposerHarness(text: "draft ")
            defer { canceled.input.detach() }
            canceled.mark("ni")
            canceled.editor.insertText(
                "", replacementRange: NSRange(location: NSNotFound, length: 0))
            canceled.editor.unmarkText()
            canceled.input.settleNativeInput()
            XCTAssertEqual(canceled.persisted, "draft ")

            let detached = NativeComposerHarness(text: "draft ")
            detached.mark("ni")
            detached.input.receiveEditorText(detached.editor.string)
            detached.restore("restored")
            XCTAssertEqual(detached.input.editorText, "draft ni")
            detached.input.detach()
            XCTAssertEqual(detached.persisted, "restored")
            XCTAssertEqual(detached.input.editorText, "restored")
        }

        func testUserCommitWinsRestorationAndMarkedReturnCannotSubmit() {
            let harness = NativeComposerHarness(text: "draft ")
            defer { harness.input.detach() }
            harness.mark("ni")
            harness.input.receiveEditorText(harness.editor.string)
            harness.restore("older server draft")
            var sent: [String] = []
            if harness.input.prepareSubmission() { sent.append(harness.persisted) }
            harness.editor.insertText(
                "你", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(
                harness.input.prepareSubmission(),
                "The candidate-confirmation transaction must not send.")
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.persisted, "draft 你")
            XCTAssertEqual(sent, [])

            if harness.input.prepareSubmission() { sent.append(harness.persisted) }
            harness.input.settleNativeInput()
            XCTAssertEqual(sent, ["draft 你"])
            harness.restore("")
            XCTAssertEqual(harness.input.editorText, "")
        }

        func testSubmissionUsesOwnedEditingEndSnapshotOnlyWithinItsTransaction() {
            let harness = NativeComposerHarness(text: "draft")
            defer { harness.input.detach() }
            harness.editor.insertText(
                " final", replacementRange: NSRange(location: NSNotFound, length: 0))
            harness.input.nativeEditingEnded(harness.snapshot())
            harness.input.nativeInput = nil
            XCTAssertTrue(harness.input.prepareSubmission())
            XCTAssertEqual(harness.persisted, "draft final")
            XCTAssertFalse(
                harness.input.prepareSubmission(), "Do not reuse a consumed editing-end snapshot.")
        }

        func testLatinPreeditUnmarksInReturnTransactionWithoutSending() {
            let harness = NativeComposerHarness(text: "draft ")
            defer { harness.input.detach() }
            harness.mark("ni")
            harness.editor.unmarkText()
            XCTAssertFalse(harness.input.prepareSubmission())
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.persisted, "draft ni")
            XCTAssertTrue(harness.input.prepareSubmission())
        }

        func testExplicitSubmissionCommitsVisiblePreeditWithoutChoosingCandidate() {
            let harness = NativeComposerHarness(text: "draft ")
            defer { harness.input.detach() }
            harness.mark("ni")
            XCTAssertTrue(harness.input.prepareExplicitSubmission())
            XCTAssertFalse(harness.editor.hasMarkedText())
            XCTAssertEqual(harness.persisted, "draft ni")
            XCTAssertFalse(harness.input.isComposing)
        }

        func testExplicitSubmissionCommitsOwnedPreeditThenUsesLatestSettledDraft() {
            let harness = NativeComposerHarness(text: "draft ")
            defer { harness.input.detach() }
            harness.mark("ni")
            harness.input.nativeEditingEnded(
                .marked, visibleText: harness.editor.attributedString())
            harness.input.nativeInput = nil
            XCTAssertTrue(harness.input.prepareExplicitSubmission())
            XCTAssertEqual(harness.persisted, "draft ni")
            harness.restore("restored draft")
            XCTAssertTrue(harness.input.prepareExplicitSubmission())
            XCTAssertEqual(harness.persisted, "restored draft")
        }

        func testExplicitSubmissionRejectsUnavailablePendingEdit() {
            let harness = NativeComposerHarness(text: "draft")
            defer { harness.input.detach() }
            harness.input.receiveEditorText("draft edit")
            harness.input.nativeInput = nil
            XCTAssertFalse(harness.input.prepareExplicitSubmission())
            XCTAssertEqual(harness.persisted, "draft")
        }

        func testExplicitSubmissionRejectsUnavailablePendingComposition() {
            let harness = NativeComposerHarness(text: "")
            defer { harness.input.detach() }
            harness.mark("ni")
            harness.input.nativeInput = nil
            XCTAssertFalse(harness.input.prepareExplicitSubmission(allowEmptyUnfocused: true))
            XCTAssertEqual(harness.persisted, "")
        }

        func testMarkedEditingEndDefersCompositionPublicationUntilSettlement() throws {
            let harness = NativeComposerHarness(text: "@a")
            defer { harness.input.detach() }
            harness.input.refreshMentionQuery()
            let query = try XCTUnwrap(harness.input.mentionQuery)
            harness.editor.setMarkedText(
                "b", selectedRange: NSRange(location: 1, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0))

            harness.input.nativeEditingEnded(
                .marked, visibleText: harness.editor.attributedString())
            harness.input.nativeInput = nil
            harness.restore("restored draft")

            XCTAssertFalse(harness.input.isComposing)
            XCTAssertEqual(harness.input.mentionQuery, query)
            XCTAssertEqual(harness.input.editorText, "@a")

            XCTAssertFalse(harness.input.prepareSubmission())

            harness.input.settleNativeInput()
            XCTAssertTrue(harness.input.isComposing)
            XCTAssertNil(harness.input.mentionQuery)
        }

        func testMentionPickerFollowsPreeditWithoutPersistingOrAcceptingReturn() throws {
            let harness = NativeComposerHarness(text: "@")
            defer { harness.input.detach() }
            let picker = ComposerMentionSuggestionsModel()
            let member = try TimelineTestFixtures.message(
                id: 1, senderID: 42, senderName: "Alice", at: 1)
            harness.mark("al")
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.persisted, "@")
            XCTAssertEqual(harness.input.mentionQuery?.query, "al")
            picker.update(harness.input.mentionQuery, search: nil, history: .init([member]))
            XCTAssertFalse(picker.handle(.accept, input: harness.input))
            XCTAssertTrue(harness.editor.hasMarkedText())
            XCTAssertTrue(picker.select(.member(42), input: harness.input))
            XCTAssertEqual(harness.persisted, "@[uid:42] ")
            XCTAssertEqual(harness.input.editorText, "@Alice ")
            XCTAssertEqual(harness.input.mentionNames, [42: "Alice"])
            XCTAssertFalse(harness.input.isComposing)
            XCTAssertNil(harness.input.mentionQuery)
        }

        func testIMEFinalCaretRefreshesMentionWithoutAnotherTextEdit() {
            let harness = NativeComposerHarness(text: "@")
            defer { harness.input.detach() }
            harness.mark("zhong")
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.input.mentionQuery?.query, "zhong")
            harness.editor.setMarkedText(
                "中", selectedRange: .init(location: 0, length: 1),
                replacementRange: harness.editor.markedRange())
            harness.input.nativeInputChanged()
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.input.mentionQuery?.query, "中")
            harness.editor.unmarkText()
            harness.editor.setSelectedRange(.init(location: 2, length: 0))
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.persisted, "@中")
            XCTAssertEqual(harness.input.mentionQuery?.query, "中")
            XCTAssertFalse(harness.input.isComposing)
        }

        func testSelectedMentionKeepsUIDWithoutTokenizingEqualPlainName() throws {
            let harness = NativeComposerHarness(text: "@Ada @a")
            defer { harness.input.detach() }
            harness.input.refreshMentionQuery()
            let query = try XCTUnwrap(harness.input.mentionQuery)
            XCTAssertTrue(harness.input.insertMention(.member(42), label: "Ada", query: query))
            XCTAssertEqual(harness.editor.string, "@Ada @Ada ")
            XCTAssertEqual(harness.persisted, "@Ada @[uid:42] ")
            XCTAssertFalse(
                harness.input.insertMention(.member(99), label: "Ada", query: query),
                "Stale result must not replace a new caret position.")
        }

        func testEveryoneRestoresWithoutConflatingMemberNamesOrLiteralCode() {
            let wire = "@[all] @[uid:2] @Everyone `@[all]`"
            let harness = NativeComposerHarness(text: wire)
            defer { harness.input.detach() }
            harness.input.setMentionNames([2: "Everyone"])
            XCTAssertEqual(harness.input.editorText, "@[all] @Everyone @Everyone `@[all]`")

            harness.input.receiveExternalText(wire, everyoneName: "Everyone")
            XCTAssertEqual(harness.input.editorText, "@Everyone @Everyone @Everyone `@[all]`")
            XCTAssertEqual(
                ComposerMentionText.wireText(harness.editor.attributedString()), wire)

            harness.input.receiveExternalText(wire)
            XCTAssertEqual(harness.input.editorText, "@[all] @Everyone @Everyone `@[all]`")
        }

        func testSelectingEveryoneReplacesOlderTokensOnBothSidesOfTheQuery() throws {
            let wire = "@[all] 🍵 @[uid:2] @all\ncode `@[all]` @[all] 🪴"
            let harness = NativeComposerHarness(text: wire)
            defer { harness.input.detach() }
            harness.input.receiveExternalText(wire, everyoneName: "Everyone")
            harness.input.setMentionNames([2: "Everyone"])
            let queryRange = (harness.editor.string as NSString).range(of: "@all")
            harness.editor.setSelectedRange(NSRange(location: NSMaxRange(queryRange), length: 0))
            harness.input.refreshMentionQuery()

            let query = try XCTUnwrap(harness.input.mentionQuery)
            XCTAssertTrue(harness.input.insertMention(.everyone, label: "Everyone", query: query))
            XCTAssertEqual(harness.persisted, "🍵 @[uid:2] @[all] \ncode `@[all]` 🪴")
            let prefix = "🍵 @Everyone @Everyone " as NSString
            XCTAssertEqual(
                harness.editor.selectedRange(), NSRange(location: prefix.length, length: 0))
        }

        func testMentionInsideCodeSerializesAsPlainTextNotABroadcast() {
            let text = NSMutableAttributedString(string: "`")
            text.append(ComposerMentionText.mention(.everyone, label: "Everyone"))
            text.append(NSAttributedString(string: "`"))
            XCTAssertEqual(ComposerMentionText.wireText(text), "`@Everyone`")
        }

        func testEditingEndDefersMentionDismissalUntilSettlement() throws {
            let harness = NativeComposerHarness(text: "@a")
            defer { harness.input.detach() }
            harness.input.refreshMentionQuery()
            let query = try XCTUnwrap(harness.input.mentionQuery)

            harness.input.nativeEditingEnded(harness.snapshot())
            XCTAssertEqual(harness.input.mentionQuery, query)

            harness.input.settleNativeInput()
            XCTAssertNil(harness.input.mentionQuery)
        }

        func testNewEditingSessionKeepsItsMentionQueryAfterAnEarlierEditingEnd() throws {
            let harness = NativeComposerHarness(text: "@a")
            defer { harness.input.detach() }
            harness.input.refreshMentionQuery()
            let query = try XCTUnwrap(harness.input.mentionQuery)

            harness.input.nativeEditingEnded(harness.snapshot())
            harness.input.nativeEditingBegan()
            harness.input.settleNativeInput()

            XCTAssertEqual(harness.input.mentionQuery, query)
        }

        func testIdenticalDraftAndEditTokensUseOnlyTheirOwnNames() {
            let wire = "@[uid:2]"
            let harness = NativeComposerHarness(text: wire)
            defer { harness.input.detach() }
            harness.input.setMentionNames([2: "Draft"])
            harness.input.receiveExternalText(wire, restoringNames: [2: "Edit"])
            XCTAssertEqual(harness.editor.string, "@Edit")
            harness.input.receiveExternalText(wire, restoringNames: [2: "Draft"])
            XCTAssertEqual(harness.editor.string, "@Draft")
            harness.input.receiveExternalText(wire, restoringNames: [:])
            XCTAssertEqual(harness.editor.string, "@" + MessageMentions.label(2, name: nil))
            XCTAssertEqual(harness.persisted, wire)
        }

        func testRestoredMentionLabelsAndQueryRespectSelectionAndIdentity() {
            let harness = NativeComposerHarness(text: "@[uid:2] @[uid:9] @a")
            defer { harness.input.detach() }
            harness.input.setMentionNames([2: "Ada"])
            XCTAssertEqual(harness.input.editorText, "@Ada @User 9 @a")
            XCTAssertEqual(harness.persisted, "@[uid:2] @[uid:9] @a")
            harness.editor.setSelectedRange(NSRange(location: 3, length: 0))
            harness.input.refreshMentionQuery()
            XCTAssertNil(harness.input.mentionQuery)
            harness.editor.setSelectedRange(NSRange(location: 13, length: 2))
            harness.input.refreshMentionQuery()
            XCTAssertNil(harness.input.mentionQuery)
            harness.editor.setSelectedRange(NSRange(location: 15, length: 0))
            harness.input.refreshMentionQuery()
            XCTAssertEqual(harness.input.mentionQuery?.query, "a")
            harness.mark("b")
            harness.input.settleNativeInput()
            XCTAssertEqual(harness.input.mentionQuery?.query, "ab")
        }
    }

    @MainActor
    private final class NativeComposerHarness {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let input = ComposerInputState()
        var persisted: String
        var events: [String] = []

        init(text: String) {
            persisted = text
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            input.configure(
                draft: Binding(
                    get: { [unowned self] in persisted },
                    set: { [unowned self] in
                        persisted = $0
                        events.append("write:\($0)")
                    }
                ),
                onCompositionChanged: { [unowned self] in
                    events.append($0 ? "composing" : "committed")
                }
            )
            input.nativeInput = self
            input.receiveExternalText(text)
            installMentionText(input.mentionText)
        }

        func snapshot() -> ComposerInputSnapshot {
            editor.hasMarkedText()
                ? .marked : .committed(ComposerMentionText.wireText(editor.attributedString()))
        }

        func insertNewline() -> Bool {
            guard !editor.hasMarkedText() else { return false }
            editor.insertNewlineIgnoringFieldEditor(nil)
            return true
        }

        var attributedText: NSAttributedString? { editor.attributedString() }
        var selection: NSRange? { editor.selectedRange() }
        var markedRange: NSRange? { editor.hasMarkedText() ? editor.markedRange() : nil }
        var canHydrateMentionLabels: Bool { !editor.hasMarkedText() }

        func installMentionText(_ text: NSAttributedString) {
            guard !editor.hasMarkedText() else { return }
            let range = editor.selectedRange()
            editor.textStorage?.setAttributedString(text)
            let start = min(range.location, text.length)
            editor.setSelectedRange(
                NSRange(location: start, length: min(range.length, text.length - start)))
        }

        func replaceMention(in range: NSRange, with text: NSAttributedString, caret: Int) -> Bool {
            editor.insertText(text, replacementRange: range)
            editor.setSelectedRange(NSRange(location: caret, length: 0))
            return true
        }

        func formatSelection(_ format: ComposerInlineFormat) -> Bool {
            guard !editor.hasMarkedText(),
                let formatted = format.wrapping(
                    editor.attributedString(), selection: editor.selectedRange())
            else { return false }
            let selection = editor.selectedRange()
            let added = formatted.length - (editor.string as NSString).length
            let replacement = formatted.attributedSubstring(
                from: NSRange(location: selection.location, length: selection.length + added))
            editor.insertText(replacement, replacementRange: selection)
            return true
        }

        func commitMarkedText() -> ComposerInputSnapshot {
            editor.unmarkText()
            editor.inputContext?.discardMarkedText()
            return snapshot()
        }

        func mark(_ text: String) {
            editor.setMarkedText(
                text, selectedRange: NSRange(location: (text as NSString).length, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            input.nativeInputChanged()
        }

        func restore(_ text: String) {
            persisted = text
            input.receiveExternalText(text)
        }
    }

    extension NativeComposerHarness: ComposerNativeInput {}
#endif
