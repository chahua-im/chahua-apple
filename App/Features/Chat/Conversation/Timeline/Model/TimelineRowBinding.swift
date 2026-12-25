import ChahuaAPI
import CoreGraphics
import Foundation

struct TimelineRowContext: Equatable {
    var isHighlighted = false
    var currentUserID: Int32?
    var isThreadTimeline = false
    var isInteractionPreview = false
}

/// Captured from the native row before presentation. Its prepared layout and
/// typography remain authoritative; an overlay must never infer a timeline width
/// from the already-measured bubble width.
struct MessageInteractionSource {
    let rect: CGRect
    let presentation: TimelineRowPresentation
    let layout: TimelineRowLayout
    var pressPoint: CGPoint? = nil
    #if os(macOS)
        /// Bubble-local coordinates, captured from the native fill or clipping path.
        let contour: CGPath
    #endif
    #if os(iOS)
        var pressFeedback: MessageBubblePressFeedback? = nil
    #endif
}

struct TimelineBubbleActions {
    var openMedia: ((MessageImageGallery) -> Void)?
    var toggleDisplayOption: ((ConversationMessageStableKey, TimelineMessageDisplayOption) -> Void)?
    var openSticker: ((String) -> Void)?
    var isStickerFavorite: ((MessageResponse) -> Bool)?
    var toggleStickerFavorite: ((MessageResponse) -> Void)?
    var addMessageToStickerPack: ((MessageResponse) -> Void)?
    var favoriteStickerIDs: Set<String> = []
    var pendingStickerIDs: Set<String> = []
    var didCopyMessage: (() -> Void)?
    var openReply: ((MessageID) -> Void)?
    var openSystemMessage: ((MessageID) -> Void)?
    var toggleBlockedGroup: ((BlockedMessageRun) -> Void)?
    var openReactionDetails: ((MessageResponse) -> Void)?
    var replyToMessage: ((MessageResponse) -> Void)?
    var editMessage: ((MessageResponse) -> Void)?
    var togglePin: ((MessageResponse) -> Void)?
    var pinnedMessageIDs: Set<MessageID> = []
    var pendingPinMessageIDs: Set<MessageID> = []
    var toggleSavedMessage: ((MessageResponse) -> Void)?
    var savedMessageIDs: Set<MessageID> = []
    var pendingSavedMessageIDs: Set<MessageID> = []
    var deleteMessage: ((MessageResponse) -> Void)?
    var openThread: ((MessageID) -> Void)?
    var openLink: ((URL) -> Void)?
    var loadInviteCard: ((String) async throws -> GroupInviteCard)?
    var openMention: ((Int32) -> Void)?
    var openFailedMessage: ((String) -> Void)?
    var openContextMenu: ((TimelineMessageRow, MessageInteractionSource) -> Void)?
    var toggleReaction: ((TimelineMessageRow, String) -> Void)?
    var pendingReactionMessageIDs: Set<MessageID> = []
    var interactionContext = MessageInteractionContext()
    var editablePendingMessageIDs: Set<String> = []
    var removablePendingMessageIDs: Set<String> = []
    var editPendingMessage: ((PendingOutgoingMessage) -> Void)?
    var removePendingMessage: ((PendingOutgoingMessage) -> Void)?
    var isSelectingMessages = false
    var selectedMessageIDs: Set<MessageID> = []
    var toggleMessageSelection: ((MessageResponse) -> Void)?
    var extendMessageSelection: ((TimelineSelectionRange.Direction) -> Void)?
    var endMessageSelection: (() -> Void)?
    var forwardMessage: ((MessageResponse) -> Void)?
    var openForwardedMessages: ((MessageResponse) -> Void)?
    var isSelectionBusy = false
    var selectionMessages: [MessageResponse] = []
    var removeSelectedMessage: ((MessageID) -> Void)?
    var openAttachment: ((AttachmentResponse, MessageID?) -> Void)?
}

struct TimelineRowBinding {
    let presentation: TimelineRowPresentation
    let layout: TimelineRowLayout
    let context: TimelineRowContext
    let actions: TimelineBubbleActions
    let mediaContext: AppMediaContext?

    var textDisplayAction: ((TimelineMessageDisplayOption) -> Void)? {
        guard let key = presentation.row.stableMessageKey, presentation.row.displayOptions != nil,
            !context.isInteractionPreview, !actions.isSelectingMessages,
            !actions.interactionContext.isReadOnly, let toggle = actions.toggleDisplayOption
        else { return nil }
        return { toggle(key, $0) }
    }

    /// A root belongs to its parent chat. Only quotes in replies seek inside
    /// the thread; read-only forwarded collections retain their own navigator.
    func openQuote(_ id: MessageID) {
        if context.isThreadTimeline, case .message(let row) = presentation.row,
            let message = row.entry.remoteMessage, message.replyRootId == nil,
            let openParent = actions.openSystemMessage, !actions.interactionContext.isReadOnly
        {
            openParent(id)
        } else {
            actions.openReply?(id)
        }
    }

    func hasSameRendering(as other: Self) -> Bool {
        presentation.row == other.presentation.row
            && presentation.layoutKey == other.presentation.layoutKey
            && presentation.environment == other.presentation.environment
            && context == other.context
            && mediaContext === other.mediaContext
            && actions.hasSameRendering(as: other.actions)
    }
}

extension TimelineBubbleActions {
    func hasSameRendering(as other: Self) -> Bool {
        (openMedia == nil) == (other.openMedia == nil)
            && (toggleDisplayOption == nil) == (other.toggleDisplayOption == nil)
            && (openSticker == nil) == (other.openSticker == nil)
            && (isStickerFavorite == nil) == (other.isStickerFavorite == nil)
            && (toggleStickerFavorite == nil) == (other.toggleStickerFavorite == nil)
            && (addMessageToStickerPack == nil) == (other.addMessageToStickerPack == nil)
            && favoriteStickerIDs == other.favoriteStickerIDs
            && pendingStickerIDs == other.pendingStickerIDs
            && (didCopyMessage == nil) == (other.didCopyMessage == nil)
            && (openReply == nil) == (other.openReply == nil)
            && (openSystemMessage == nil) == (other.openSystemMessage == nil)
            && (toggleBlockedGroup == nil) == (other.toggleBlockedGroup == nil)
            && (openReactionDetails == nil) == (other.openReactionDetails == nil)
            && (replyToMessage == nil) == (other.replyToMessage == nil)
            && (editMessage == nil) == (other.editMessage == nil)
            && (togglePin == nil) == (other.togglePin == nil)
            && pinnedMessageIDs == other.pinnedMessageIDs
            && pendingPinMessageIDs == other.pendingPinMessageIDs
            && (toggleSavedMessage == nil) == (other.toggleSavedMessage == nil)
            && savedMessageIDs == other.savedMessageIDs
            && pendingSavedMessageIDs == other.pendingSavedMessageIDs
            && (deleteMessage == nil) == (other.deleteMessage == nil)
            && (openThread == nil) == (other.openThread == nil)
            && (openLink == nil) == (other.openLink == nil)
            && (loadInviteCard == nil) == (other.loadInviteCard == nil)
            && (openMention == nil) == (other.openMention == nil)
            && (openFailedMessage == nil) == (other.openFailedMessage == nil)
            && (openContextMenu == nil) == (other.openContextMenu == nil)
            && (toggleReaction == nil) == (other.toggleReaction == nil)
            && (editPendingMessage == nil) == (other.editPendingMessage == nil)
            && (removePendingMessage == nil) == (other.removePendingMessage == nil)
            && pendingReactionMessageIDs == other.pendingReactionMessageIDs
            && editablePendingMessageIDs == other.editablePendingMessageIDs
            && removablePendingMessageIDs == other.removablePendingMessageIDs
            && interactionContext == other.interactionContext
            && isSelectingMessages == other.isSelectingMessages
            && selectedMessageIDs == other.selectedMessageIDs
            && (toggleMessageSelection == nil) == (other.toggleMessageSelection == nil)
            && (endMessageSelection == nil) == (other.endMessageSelection == nil)
            && (forwardMessage == nil) == (other.forwardMessage == nil)
            && (openForwardedMessages == nil) == (other.openForwardedMessages == nil)
            && isSelectionBusy == other.isSelectionBusy
            && (removeSelectedMessage == nil) == (other.removeSelectedMessage == nil)
            && (openAttachment == nil) == (other.openAttachment == nil)
    }

    func canEditPendingMessage(_ pending: PendingOutgoingMessage) -> Bool {
        editablePendingMessageIDs.contains(pending.clientGeneratedID)
            && editPendingMessage != nil
            && pending.canEdit
    }

    func canRemovePendingMessage(_ pending: PendingOutgoingMessage) -> Bool {
        removablePendingMessageIDs.contains(pending.clientGeneratedID)
            && removePendingMessage != nil
            && pending.canRemove
    }

    func pinContext(for row: TimelineMessageRow, base: MessageInteractionContext)
        -> MessageInteractionContext
    {
        var result = base
        let id = row.entry.serverID
        result.isPinned = id.map(pinnedMessageIDs.contains) ?? false
        result.isUpdatingPin = togglePin == nil || (id.map(pendingPinMessageIDs.contains) ?? false)
        result.isSaved = id.map(savedMessageIDs.contains) ?? false
        result.canSave =
            toggleSavedMessage != nil
            && !(id.map(pendingSavedMessageIDs.contains) ?? false)
        return result
    }

    /// Pending sends have no server ID and cannot have a reaction request in flight.
    func isReacting(to entry: ConversationTimelineEntry) -> Bool {
        entry.serverID.map(pendingReactionMessageIDs.contains) ?? false
    }
}
