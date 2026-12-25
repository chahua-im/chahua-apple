import ChahuaAPI
import Foundation
import XCTest

@testable import chahua_apple

@MainActor
final class MessageActionPolicyTests: XCTestCase {
    private let writable = MessageInteractionContext(canWrite: true, speakingMode: .unrestricted)

    func testOfflineSendEvidenceIsScopedAndDoesNotAuthorizeServerActions() {
        var context = MessageInteractionContext(
            canWrite: true, isAdmin: true, isThreadView: true,
            canSave: true, canUseNetworkActions: false)

        XCTAssertTrue(context.canStageDraft)
        XCTAssertFalse(context.canSend)

        context.savedSendDecision = false
        XCTAssertFalse(context.canStageDraft)
        XCTAssertFalse(context.canSend)

        context.savedSendDecision = true
        XCTAssertTrue(context.canStageDraft)
        XCTAssertTrue(context.canSend)
        XCTAssertNil(context.resolvedSendDecision)
        XCTAssertFalse(context.canSendOnline(isThreadReply: true))
        let policy = MessageActionPolicy(
            messageType: .text, text: "Saved message", isOwn: true, hasReactions: true,
            isThreadReply: true, context: context)
        XCTAssertEqual(policy.availability(of: .reply), .enabled)
        XCTAssertEqual(policy.availability(of: .forward), .enabled)
        for action in [MessageMenuAction.edit, .delete, .reactionDetails, .save, .pin, .thread] {
            XCTAssertEqual(policy.availability(of: action), .hidden)
        }
        XCTAssertFalse(policy.canReact)

        context.isReadOnly = true
        XCTAssertFalse(context.canStageDraft)
        XCTAssertFalse(context.canSend)
    }

    func testSavedEvidenceBridgesUnresolvedOnlinePermissionButNotResolvedDenial() {
        var context = MessageInteractionContext(
            canWrite: true, isThreadView: true, speakingMode: .repliesOnly,
            isSendPermissionResolved: false)
        XCTAssertTrue(context.canStageDraft)
        XCTAssertFalse(context.canSend)
        context.savedSendDecision = true
        XCTAssertTrue(context.canStageDraft)
        XCTAssertTrue(context.canSend)
        XCTAssertFalse(context.canSendOnline(isThreadReply: true))
        context.isSendPermissionResolved = true
        XCTAssertEqual(context.resolvedSendDecision, false)
        XCTAssertFalse(context.canStageDraft)
        XCTAssertFalse(context.canSend)
        context.hasExistingThread = true
        XCTAssertTrue(context.canStageDraft)
        XCTAssertTrue(context.canSend)
    }

    func testPendingEditAndRemovalEligibilityRespectsPhaseAndKind() {
        var actions = TimelineBubbleActions()
        actions.editablePendingMessageIDs = ["middle", "file", "audio"]
        actions.removablePendingMessageIDs = actions.editablePendingMessageIDs
        actions.editPendingMessage = { _ in }
        actions.removePendingMessage = { _ in }
        let phases: [(OutboxPhase, Bool, Bool)] = [
            (.preparing(progress: ["slot": 0.5]), true, true),
            (.queued(blockedBy: "earlier"), true, true),
            (.sending, false, false),
            (
                .failed(
                    .init(stage: .preparation, reason: .attachment, retry: .manual), nextRetry: nil),
                true, true
            ),
            (
                .failed(
                    .init(stage: .create, reason: .unknownOutcome, retry: .automatic),
                    nextRetry: .distantFuture), false, true
            ),
        ]
        for (phase, canEdit, canRemove) in phases {
            let middle = TimelineTestFixtures.pending(id: "middle", phase: phase)
            XCTAssertEqual(actions.canEditPendingMessage(middle), canEdit)
            XCTAssertEqual(actions.canRemovePendingMessage(middle), canRemove)
            let file = TimelineTestFixtures.pending(id: "file", type: .file, phase: phase)
            XCTAssertEqual(actions.canEditPendingMessage(file), canEdit)
            XCTAssertEqual(actions.canRemovePendingMessage(file), canRemove)
            let audio = TimelineTestFixtures.pending(id: "audio", type: .audio, phase: phase)
            XCTAssertFalse(actions.canEditPendingMessage(audio))
            XCTAssertEqual(actions.canRemovePendingMessage(audio), canRemove)
        }
        XCTAssertFalse(actions.canEditPendingMessage(TimelineTestFixtures.pending(id: "other")))
        XCTAssertFalse(actions.canRemovePendingMessage(TimelineTestFixtures.pending(id: "other")))
        actions.editablePendingMessageIDs.remove("middle")
        XCTAssertFalse(actions.canEditPendingMessage(TimelineTestFixtures.pending(id: "middle")))
        XCTAssertTrue(actions.canRemovePendingMessage(TimelineTestFixtures.pending(id: "middle")))
    }

    func testPendingActionEqualityTracksBothEligibilitySetsAndCallbackPresence() {
        let original = TimelineBubbleActions()
        var changed = original
        changed.editablePendingMessageIDs = ["middle"]
        XCTAssertFalse(original.hasSameRendering(as: changed))
        changed = original
        changed.removablePendingMessageIDs = ["middle"]
        XCTAssertFalse(original.hasSameRendering(as: changed))
        changed = original
        changed.editPendingMessage = { _ in }
        XCTAssertFalse(original.hasSameRendering(as: changed))
        changed = original
        changed.removePendingMessage = { _ in }
        XCTAssertFalse(original.hasSameRendering(as: changed))
        var samePresence = changed
        samePresence.removePendingMessage = { _ in }
        XCTAssertTrue(changed.hasSameRendering(as: samePresence))
    }

    func testForwardedPendingTextCannotEnterEditorEvenWithEditableID() throws {
        var pending = TimelineTestFixtures.pending(id: "forward")
        pending.forwardRequest = LocalForwardRequest(
            sourceChatID: "source", sources: [try TimelineTestFixtures.message(id: 1, at: 0)])
        let actions = TimelineBubbleActions(
            editablePendingMessageIDs: ["forward"], removablePendingMessageIDs: ["forward"],
            editPendingMessage: { _ in }, removePendingMessage: { _ in })
        XCTAssertFalse(actions.canEditPendingMessage(pending))
        XCTAssertTrue(actions.canRemovePendingMessage(pending))
    }
    func testSpeakingModesRestrictWritesWithoutRemovingReactionDeleteOrForward() {
        let cases: [(SpeakingMode, Bool, Bool, Bool)] = [
            (.unrestricted, true, true, true),
            (.threadsOnly, false, true, true),
            (.repliesOnly, false, false, true),
            (.readOnly, false, false, false),
        ]
        for (mode, mainAllowed, creationAllowed, replyAllowed) in cases {
            let context = MessageInteractionContext(canWrite: true, speakingMode: mode)
            let main = MessageActionPolicy(
                messageType: .text, text: "Own message", isOwn: true,
                hasReactions: true, context: context)
            XCTAssertEqual(main.availability(of: .reply), mainAllowed ? .enabled : .disabled)
            XCTAssertEqual(main.availability(of: .edit), mainAllowed ? .enabled : .hidden)
            XCTAssertEqual(main.availability(of: .thread), creationAllowed ? .enabled : .disabled)
            XCTAssertEqual(main.availability(of: .delete), .enabled)
            XCTAssertEqual(main.availability(of: .forward), .enabled)
            XCTAssertTrue(main.canReact)

            var thread = context
            thread.isThreadView = true
            thread.hasExistingThread = true
            let reply = MessageActionPolicy(
                messageType: .text, text: "Own reply", isOwn: true,
                isThreadReply: true, context: thread)
            XCTAssertEqual(reply.availability(of: .reply), replyAllowed ? .enabled : .disabled)
            XCTAssertEqual(reply.availability(of: .edit), replyAllowed ? .enabled : .hidden)
            let root = MessageActionPolicy(
                messageType: .text, text: "Thread root", isOwn: true, context: thread)
            XCTAssertEqual(root.availability(of: .edit), mainAllowed ? .enabled : .hidden)

            thread.hasExistingThread = false
            XCTAssertEqual(thread.canSend, creationAllowed)
        }
    }

    func testGroupWriteRestrictionBlocksMemberAndAdminContentButPreservesHistoryAndPins() {
        for isAdmin in [false, true] {
            for isThreadView in [false, true] {
                let context = MessageInteractionContext(
                    canWrite: true, groupChatWriteRestricted: true, isAdmin: isAdmin,
                    isThreadView: isThreadView, canSave: true, speakingMode: .unrestricted,
                    hasExistingThread: true, savedSendDecision: true)
                let policy = MessageActionPolicy(
                    messageType: .text, text: "Own message", isOwn: true, hasReactions: true,
                    isThreadReply: isThreadView, context: context)
                XCTAssertTrue(context.canWrite)
                XCTAssertFalse(context.canWriteContent)
                XCTAssertFalse(context.canStageDraft)
                XCTAssertFalse(context.canSend)
                XCTAssertFalse(context.canSendOnline(isThreadReply: isThreadView))
                XCTAssertFalse(context.canCreateThread)
                XCTAssertFalse(policy.canReact)
                for action in [MessageMenuAction.reply, .thread] {
                    XCTAssertEqual(
                        policy.availability(of: action),
                        action == .thread && isThreadView
                            ? .hidden : .disabled)
                }
                for action in [MessageMenuAction.edit, .delete] {
                    XCTAssertEqual(policy.availability(of: action), .hidden)
                }
                for action in [
                    MessageMenuAction.copy, .copyLink, .forward, .save, .select, .reactionDetails,
                ] {
                    XCTAssertEqual(policy.availability(of: action), .enabled)
                }
                XCTAssertEqual(
                    policy.availability(of: .pin),
                    isAdmin ? .enabled : .hidden)
                var pinned = context
                pinned.isPinned = true
                XCTAssertEqual(
                    MessageActionPolicy(messageType: .text, context: pinned)
                        .availability(of: .unpin),
                    isAdmin ? .enabled : .hidden)
            }
        }
    }

    func testGroupWriteRestrictionOverridesOfflineAndUnresolvedSavedPermission() {
        for canUseNetworkActions in [false, true] {
            for isSendPermissionResolved in [false, true] {
                var context = MessageInteractionContext(
                    canWrite: true, groupChatWriteRestricted: true, isAdmin: true,
                    isThreadView: true, speakingMode: .unrestricted,
                    hasExistingThread: true, canUseNetworkActions: canUseNetworkActions,
                    isSendPermissionResolved: isSendPermissionResolved, savedSendDecision: true)
                XCTAssertEqual(context.resolvedSendDecision, false)
                XCTAssertFalse(context.canStageDraft)
                XCTAssertFalse(context.canSend)
                XCTAssertFalse(context.canSendOnline(isThreadReply: true))
                XCTAssertFalse(context.canCreateThread)

                context.groupChatWriteRestricted = false
                XCTAssertTrue(context.canStageDraft)
                XCTAssertTrue(context.canSend)
            }
        }
    }

    func testGroupWriteRestrictionDoesNotAffectWritableDMContentOrPins() {
        let context = MessageInteractionContext(
            isDM: true, canWrite: true, groupChatWriteRestricted: true,
            canSave: true, speakingMode: .readOnly)
        let policy = MessageActionPolicy(
            messageType: .text, text: "Own DM", isOwn: true, context: context)
        XCTAssertTrue(context.canWriteContent)
        XCTAssertTrue(context.canStageDraft)
        XCTAssertTrue(context.canSend)
        XCTAssertTrue(context.canSendOnline(isThreadReply: true))
        XCTAssertTrue(context.canCreateThread)
        XCTAssertTrue(policy.canReact)
        for action in [MessageMenuAction.reply, .thread, .edit, .delete, .pin, .forward, .save] {
            XCTAssertEqual(policy.availability(of: action), .enabled)
        }
    }

    func testUnknownSpeakingModeDoesNotGrantGroupWritesButAdminAndDMRemainExempt() {
        XCTAssertFalse(MessageInteractionContext(canWrite: true).canSend)
        XCTAssertTrue(MessageInteractionContext(isDM: true, canWrite: true).canSend)
        XCTAssertTrue(
            MessageInteractionContext(canWrite: true, isAdmin: true, speakingMode: .readOnly)
                .canSend)
        XCTAssertFalse(MessageInteractionContext(isDM: true, isAdmin: true).canSend)
    }

    func testTextMessagesEnableAvailableHistoryAndConversationActions() {
        let policy = MessageActionPolicy(messageType: .text, text: "Hello", context: writable)
        XCTAssertEqual(policy.availability(of: .copy), .enabled)
        XCTAssertEqual(policy.availability(of: .reply), .enabled)
        XCTAssertEqual(policy.availability(of: .thread), .enabled)
        XCTAssertEqual(policy.availability(of: .delete), .hidden)
        XCTAssertEqual(policy.availability(of: .edit), .hidden)
    }

    func testWhitespaceAndNonTextMediaCannotBeCopied() {
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, text: " \n\t ").availability(of: .copy), .hidden
        )
        XCTAssertEqual(
            MessageActionPolicy(messageType: .audio, text: "transcript").availability(of: .copy),
            .hidden)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .file, text: "caption").availability(of: .copy),
            .enabled)
    }

    func testOwnershipAndAdminHaveDifferentEditAndDeletePermissions() {
        let owner = MessageActionPolicy(
            messageType: .text, text: "Mine", isOwn: true, context: writable)
        XCTAssertEqual(owner.availability(of: .edit), .enabled)
        XCTAssertEqual(owner.availability(of: .delete), .enabled)
        XCTAssertEqual(owner.availability(of: .pin), .hidden)

        let admin = MessageActionPolicy(
            messageType: .text,
            context: .init(canWrite: true, isAdmin: true, isPinned: true))
        XCTAssertEqual(admin.availability(of: .edit), .hidden)
        XCTAssertEqual(admin.availability(of: .delete), .enabled)
        XCTAssertEqual(admin.availability(of: .pin), .hidden)
        XCTAssertEqual(admin.availability(of: .unpin), .enabled)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .file, isOwn: true, context: writable)
                .availability(of: .edit), .hidden)
    }
    func testCaptionlessPublishedTextCanBeEditedWithoutGrantingCopyOrOtherAuthorsAccess() {
        let captions: [String?] = [nil, "", " \n"]
        for text in captions {
            let own = MessageActionPolicy(
                messageType: .text, text: text, isOwn: true, context: writable)
            XCTAssertEqual(own.availability(of: .edit), .enabled)
            XCTAssertEqual(own.availability(of: .copy), .hidden)
            XCTAssertEqual(
                MessageActionPolicy(messageType: .text, text: text, context: writable)
                    .availability(of: .edit), .hidden)
            XCTAssertEqual(
                MessageActionPolicy(
                    messageType: .text, text: text, isDeleted: true, isOwn: true, context: writable
                )
                .availability(of: .edit), .hidden)
            XCTAssertEqual(
                MessageActionPolicy(
                    messageType: .text, text: text, isOwn: true, isForwarded: true,
                    context: writable
                ).availability(of: .edit), .hidden)
        }
    }

    func testRecalledPinnedMessagesCanOnlyBeUnpinnedByAnAuthorizedIdleScope() {
        for isDM in [false, true] {
            var context = MessageInteractionContext(
                isDM: isDM, canWrite: true, isAdmin: !isDM, isPinned: true)
            func policy() -> MessageActionPolicy {
                MessageActionPolicy(messageType: .text, isDeleted: true, context: context)
            }
            XCTAssertEqual(policy().availability(of: .unpin), .enabled)
            XCTAssertEqual(policy().availability(of: .pin), .hidden)
            context.isPinned = false
            XCTAssertEqual(policy().availability(of: .unpin), .hidden)
            context.isPinned = true
            context.isUpdatingPin = true
            XCTAssertEqual(policy().availability(of: .unpin), .hidden)
            context.isUpdatingPin = false
            context.canUseNetworkActions = false
            XCTAssertEqual(policy().availability(of: .unpin), .hidden)
            context.canUseNetworkActions = true
            context.canWrite = false
            XCTAssertEqual(policy().availability(of: .unpin), .hidden)
        }
        XCTAssertEqual(
            MessageActionPolicy(
                messageType: .text, isDeleted: true,
                context: .init(canWrite: true, isPinned: true)
            ).availability(of: .unpin), .hidden)
    }

    func testPinActionsAllowThreadAdminsAndBlockPendingMutations() {
        let admin = MessageInteractionContext(canWrite: true, isAdmin: true)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: admin).availability(of: .pin), .enabled
        )
        var context = admin
        context.isThreadView = true
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: context).availability(of: .pin),
            .enabled)
        context.isUpdatingPin = true
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: context).availability(of: .pin),
            .hidden)
        context.isPinned = true
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: context).availability(of: .unpin),
            .hidden)
    }

    func testWritableDMPinsDoNotRequireAdminButGroupsAndInactiveDMsRemainRestricted() {
        var dm = MessageInteractionContext(isDM: true, canWrite: true, isThreadView: true)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: dm).availability(of: .pin), .enabled)
        dm.isPinned = true
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: dm).availability(of: .unpin), .enabled)
        dm.isReadOnly = true
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: dm).availability(of: .unpin), .hidden)
        dm.isReadOnly = false
        dm.canWrite = false
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: dm).availability(of: .unpin), .hidden)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: writable).availability(of: .pin),
            .hidden)
    }

    func testBrowserChatLinksKeepExactIDsAndRejectOtherRoutes() throws {
        let url = URL(string: "https://chahua.app/chats/chat/9007199254740993")!
        let link = try XCTUnwrap(
            ChatPermalink(url: url.appending(path: "thread/9223372036854775807")))
        XCTAssertEqual(link.chatID, "9007199254740993")
        XCTAssertEqual(link.threadID, MessageID(UInt64(Int64.max)))
        XCTAssertNil(ChatPermalink(url: url)?.threadID)
        for path in [
            "thread/0", "thread/-1", "thread/9223372036854775808", "unknown/42", "thread/2/extra",
        ] {
            XCTAssertNil(ChatPermalink(url: url.appending(path: path)))
        }
    }

    func testMessageLinksKeepFullWidthIDsAndExcludeDMsAndPendingMessages() throws {
        let link = try XCTUnwrap(
            MessagePermalink(
                chatID: "18446744073709551615", messageID: MessageID(9_007_199_254_740_993)))
        let decoded = try XCTUnwrap(MessagePermalink(url: link.url))
        XCTAssertEqual(decoded, link)
        XCTAssertTrue(link.url.path.hasPrefix("/m/"))
        XCTAssertEqual(link.url.scheme, "https")
        XCTAssertEqual(link.url.host, "chahua.app")
        XCTAssertEqual(
            GroupInviteLink.url(code: "invitation-code")?.absoluteString,
            "https://chahua.app/chats/join/invitation-code")
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: writable).availability(of: .copyLink),
            .enabled)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: .init(isDM: true, canWrite: true))
                .availability(of: .copyLink), .hidden)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, isPending: true, context: writable)
                .availability(of: .copyLink), .hidden)
        XCTAssertNil(MessagePermalink(url: URL(string: "https://example.com/m/not-a-message")!))
    }

    func testSavingRequiresLoadedScopeAndKeepsDeletedContentUnavailable() {
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: writable).availability(of: .save),
            .hidden)
        var loaded = writable
        loaded.canSave = true
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, context: loaded).availability(of: .save),
            .enabled)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .forwarded, context: loaded).availability(of: .save),
            .enabled)
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, isDeleted: true, context: loaded)
                .availability(of: .save), .hidden)
    }

    func testExistingThreadsCanOpenWithoutPermissionToCreateNestedThreads() {
        XCTAssertEqual(
            MessageActionPolicy(messageType: .text, hasThreadInfo: true, context: writable)
                .availability(of: .thread), .enabled)
        XCTAssertEqual(
            MessageActionPolicy(
                messageType: .text, context: .init(canWrite: true, isThreadView: true)
            )
            .availability(of: .thread), .hidden)
        for type in [MessageType.audio, .file] {
            XCTAssertEqual(
                MessageActionPolicy(messageType: type, context: writable)
                    .availability(of: .thread), .enabled)
            XCTAssertEqual(
                MessageActionPolicy(messageType: type, isThreadReply: true, context: writable)
                    .availability(of: .thread), .hidden)
        }
    }

    func testStickerAndInviteUseTheirRestrictedActionSets() {
        let context = MessageInteractionContext(canWrite: true, isAdmin: true)
        let sticker = MessageActionPolicy(
            messageType: .sticker, text: "Sticker", isOwn: true,
            hasReactions: true, context: context)
        XCTAssertEqual(sticker.availability(of: .forward), .enabled)
        XCTAssertEqual(sticker.availability(of: .select), .enabled)
        XCTAssertEqual(sticker.availability(of: .edit), .hidden)
        XCTAssertEqual(sticker.availability(of: .delete), .enabled)
        XCTAssertFalse(sticker.canReact)
        let invite = MessageActionPolicy(
            messageType: .invite, text: "Invite", isOwn: true,
            hasReactions: true, context: context)
        XCTAssertEqual(invite.availability(of: .forward), .hidden)
        XCTAssertEqual(invite.availability(of: .select), .enabled)
        XCTAssertEqual(invite.availability(of: .delete), .enabled)
        XCTAssertFalse(invite.canReact)
    }

    func testDeadDMRetainsReadOnlyHistoryActionsWithoutWritesOrLinks() {
        let policy = MessageActionPolicy(
            messageType: .text, text: "History", isOwn: true,
            hasReactions: true, context: .init(isDM: true, isAdmin: true))
        XCTAssertEqual(policy.availability(of: .forward), .enabled)
        XCTAssertEqual(policy.availability(of: .select), .enabled)
        XCTAssertFalse(policy.canReact)
        XCTAssertEqual(policy.availability(of: .copy), .enabled)
        XCTAssertEqual(policy.availability(of: .delete), .hidden)
        XCTAssertEqual(policy.availability(of: .copyLink), .hidden)
        XCTAssertEqual(policy.availability(of: .reactionDetails), .enabled)
    }

    func testForwardedTextCannotBeEditedAndCapturedHistoryHasNoMutationActions() {
        let forwarded = MessageActionPolicy(
            messageType: .text, text: "Captured text", isOwn: true,
            isForwarded: true, context: writable)
        XCTAssertEqual(forwarded.availability(of: .edit), .hidden)
        XCTAssertEqual(forwarded.availability(of: .forward), .enabled)
        let readOnly = MessageActionPolicy(
            messageType: .text, text: "Captured text", isOwn: true, hasReactions: true,
            context: .init(canWrite: true, isAdmin: true, isReadOnly: true))
        XCTAssertTrue(readOnly.actions.isEmpty)
        XCTAssertFalse(readOnly.canReact)
        let placeholder = MessageActionPolicy(
            messageType: .placeholder, text: "pendingAudio", isOwn: true, context: writable)
        XCTAssertEqual(placeholder.availability(of: .copy), .hidden)
        XCTAssertEqual(placeholder.availability(of: .edit), .hidden)
        XCTAssertEqual(placeholder.availability(of: .forward), .enabled)
    }

    func testPendingSystemAndDeletedMessagesCannotMutate() {
        let pending = MessageActionPolicy(
            messageType: .text, text: "Sending", isPending: true,
            isOwn: true, context: writable)
        XCTAssertEqual(pending.actions, [.copy])
        XCTAssertFalse(pending.canReact)
        let system = MessageActionPolicy(
            messageType: .system, text: "Joined", isOwn: true, context: writable)
        XCTAssertEqual(system.actions, [.copy])
        XCTAssertFalse(system.canReact)
        let deleted = MessageActionPolicy(
            messageType: .text, text: "Stale sensitive text", isDeleted: true,
            isOwn: true, hasReactions: true, context: writable)
        XCTAssertEqual(deleted.availability(of: .reply), .enabled)
        XCTAssertEqual(deleted.availability(of: .copy), .hidden)
        XCTAssertEqual(deleted.availability(of: .reactionDetails), .enabled)
        XCTAssertFalse(deleted.canReact)
    }

    func testDeletedMessagesRetainTypeAndDMRestrictions() {
        let deletedSticker = MessageActionPolicy(
            messageType: .sticker, isDeleted: true,
            hasReactions: true, context: writable)
        XCTAssertEqual(deletedSticker.actions, [.reply, .copyLink])
        let deletedInvite = MessageActionPolicy(
            messageType: .invite, isDeleted: true,
            hasReactions: true, context: .init(canWrite: true, isAdmin: true))
        XCTAssertEqual(deletedInvite.actions, [.reply])
        let deletedDeadDM = MessageActionPolicy(
            messageType: .text, isDeleted: true,
            hasReactions: true, context: .init(isDM: true))
        XCTAssertEqual(deletedDeadDM.actions, [.reactionDetails])
    }

    func testReactionDetailsRequirePublishedReactions() {
        let withoutReactions = MessageActionPolicy(messageType: .text, context: writable)
        XCTAssertEqual(withoutReactions.availability(of: .reactionDetails), .hidden)
        let pending = MessageActionPolicy(
            messageType: .text, isPending: true, hasReactions: true, context: writable)
        XCTAssertEqual(pending.availability(of: .reactionDetails), .hidden)
    }

    func testStickerFavoritesAndConversionRequireLiveApplicableMessages() {
        let sticker = MessageActionPolicy(messageType: .sticker, context: writable)
        XCTAssertEqual(sticker.availability(of: .favorite), .enabled)
        XCTAssertEqual(sticker.availability(of: .save), .hidden)
        XCTAssertEqual(sticker.availability(of: .toSticker), .hidden)
        let image = MessageActionPolicy(
            messageType: .text, hasSingleImageWithoutText: true, context: writable)
        XCTAssertEqual(image.availability(of: .toSticker), .enabled)
        XCTAssertEqual(image.availability(of: .favorite), .hidden)
        for policy in [
            MessageActionPolicy(
                messageType: .text, isDeleted: true, hasSingleImageWithoutText: true,
                context: writable),
            MessageActionPolicy(
                messageType: .text, isPending: true, hasSingleImageWithoutText: true,
                context: writable),
            MessageActionPolicy(
                messageType: .text, isForwarded: true, hasSingleImageWithoutText: true,
                context: writable),
            MessageActionPolicy(
                messageType: .text, hasSingleImageWithoutText: true,
                context: .init(canUseNetworkActions: false)),
        ] {
            XCTAssertEqual(policy.availability(of: .toSticker), .hidden)
        }
        XCTAssertEqual(
            MessageActionPolicy(
                messageType: .sticker, context: .init(canUseNetworkActions: false)
            ).availability(of: .favorite), .hidden)
    }

    func testPersonalLimitAllowsRemovalButNotAnotherUsersReaction() throws {
        let mine = try (0..<5).map { try reaction("mine-\($0)", mine: true) }
        let policy = MessageReactionEligibility(
            canReact: true, isReacting: false,
            reactions: mine + [try reaction("other", mine: false)])
        XCTAssertTrue(policy.personalLimitReached)
        XCTAssertTrue(policy.canToggle("mine-0"))
        XCTAssertFalse(policy.canToggle("other"))
        XCTAssertFalse(policy.canToggle("new"))
        XCTAssertTrue(policy.isSelected("mine-0"))
    }

    func testDistinctLimitAllowsExistingReactionAndAuthoritativeUnknownOwnership() throws {
        let reactions = try (0..<50).map {
            try reaction("emoji-\($0)", mine: $0 == 0 ? nil : false)
        }
        let policy = MessageReactionEligibility(
            canReact: true, isReacting: false, reactions: reactions)
        XCTAssertTrue(policy.distinctLimitReached)
        XCTAssertTrue(policy.canToggle("emoji-0"))
        XCTAssertFalse(policy.isSelected("emoji-0"))
        XCTAssertTrue(policy.canToggle("emoji-1"))
        XCTAssertFalse(policy.canToggle("new"))
    }

    func testUnknownOwnershipRemainsResolvableAtPersonalLimit() throws {
        let reactions =
            try (0..<5).map { try reaction("mine-\($0)", mine: true) }
            + [reaction("unknown", mine: nil)]
        let policy = MessageReactionEligibility(
            canReact: true, isReacting: false, reactions: reactions)
        XCTAssertTrue(policy.canToggle("unknown"))
        XCTAssertFalse(policy.isSelected("unknown"))
    }

    func testPendingRequestAndReadOnlyConversationDisableEvenRemovals() throws {
        let selected = [try reaction("👍", mine: true)]
        XCTAssertFalse(
            MessageReactionEligibility(canReact: true, isReacting: true, reactions: selected)
                .canToggle("👍"))
        XCTAssertFalse(
            MessageReactionEligibility(canReact: false, isReacting: false, reactions: selected)
                .canToggle("👍"))
    }

    func testRecordingRecentChoicesPreservesPinnedOrderAndDeduplicates() {
        let stored = MessageReactionPreferences.recording("😮", in: "❤️|😮|😂|😮")
        XCTAssertEqual(MessageReactionPreferences.recent(from: stored), ["😮", "❤️", "😂"])
        XCTAssertEqual(MessageReactionPreferences.quick(from: stored), ["👍", "😮", "❤️", "😂"])
        XCTAssertEqual(MessageReactionPreferences.recording("👍", in: stored), stored)
    }

    private func reaction(_ emoji: String, mine: Bool?) throws -> ReactionSummary {
        var value: [String: Any] = ["emoji": emoji, "count": 1]
        if let mine { value["reactedByMe"] = mine }
        return try JSONDecoder().decode(
            ReactionSummary.self, from: JSONSerialization.data(withJSONObject: value))
    }
}
