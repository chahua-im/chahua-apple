window.TEST_PLAN = {
  // Stable IDs retain existing results and backups.
  version: '2026-11-28',
  sections: [
    {
      id: 'prepare',
      title: 'Setup',
      tests: [
        { id: 'prepare-build-server', title: 'Test build and server', platforms: ['iOS', 'macOS'], checks: ['Correct build, device and nonproduction server.'] },
        { id: 'prepare-accounts-roles', title: 'Accounts and roles', platforms: ['iOS', 'macOS'], checks: ['Two accounts, a peer client, direct messages (DMs), and owner/admin/member roles.'] },
        { id: 'prepare-capabilities', title: 'Server and device setup', platforms: ['iOS', 'macOS'], checks: ['Uploads, search, push and app links enabled; signed builds ready for sharing tests.'] },
        { id: 'prepare-message-corpus', title: 'Test content', platforms: ['iOS', 'macOS'], checks: ['Long histories, threads, unread messages, media and files ready.'] }
      ]
    },
    {
      id: 'authentication',
      title: 'Sign-in and accounts',
      tests: [
        { id: 'auth-credential-sign-in', title: 'Sign in', platforms: ['iOS', 'macOS'], checks: ['Valid/invalid credentials, empty input and repeated submission.'] },
        { id: 'auth-online-restoration', title: 'Session restore', platforms: ['iOS', 'macOS'], checks: ['Relaunch stays signed in; account content and drafts return.'] },
        { id: 'auth-expiry-and-transient-failure', title: 'Session errors', platforms: ['iOS', 'macOS'], checks: ['A rejected session returns to sign-in. After a temporary restore failure, Retry keeps the saved sign-in; Sign out clears it and returns to sign-in without deleting local work.'] },
        { id: 'auth-slow-attempt-fencing', title: 'Slow sign-in', platforms: ['iOS', 'macOS'], checks: ['Slow feedback, timeout and Retry; old attempts cannot replace the current session.'] },
        { id: 'auth-account-server-isolation', title: 'Account isolation', platforms: ['iOS', 'macOS'], checks: ['No messages, drafts or permissions leak between accounts or servers.'] }
      ]
    },
    {
      id: 'conversation-navigation',
      title: 'Conversation list',
      tests: [
        { id: 'navigation-list-scopes', title: 'Tabs and navigation', platforms: ['iOS', 'macOS'], checks: ['All, Groups, Direct Messages, Threads, Archived and Settings.', 'Back preserves selection, scroll and draft.'] },
        { id: 'navigation-list-header-ios', title: 'Conversation list header — iPhone and iPad', platforms: ['iOS'], checks: ['On iPhone and full-screen iPad, the avatar, tabs and zoom-in icon share one row. Avatar opens Settings.', 'In full-screen and windowed iPad split layout, the sidebar reaches the window edges with one thin divider and no contrasting border. In a window the zoom-in icon sits beside the window controls, above the avatar and tabs.', 'Check a single-digit badge, 999+, and a mention badge in both Chinese languages and in a narrow sidebar.', 'Tap the zoom-in button to open Search directly. Pull down on the list to refresh without showing Search.'] },
        { id: 'navigation-compact-ipad-timeline-header', title: 'Compact timeline header — windowed iPad', platforms: ['iOS'], checks: ['Narrow an iPad window with a chat open. Back clears the window controls and the title centers between Back and the trailing controls.', 'Repeat with a long title and a Back badge. Restore full screen or widen to split layout and check that the normal header returns. Check that iPhone is unchanged.'] },
        { id: 'navigation-list-header-macos', title: 'Conversation list header — macOS', platforms: ['macOS'], checks: ['The zoom-in icon stays clear of the window controls. In full screen it moves beside the avatar and tabs; in a window it returns to the title band.', 'Check badges in both Chinese languages at minimum sidebar width. The avatar opens Settings.', 'Open Search directly with the zoom-in button or Command-K. Enter or exit full screen with Search open: the query and focus are retained. Close with the button or Escape. Archived Back restores the list without moving the window controls.'] },
        { id: 'navigation-conversation-actions', title: 'Open conversation search', platforms: ['iOS', 'macOS'], checks: ['The zoom-in icon opens Search directly, without a menu. Check the accessibility label in Simplified and Traditional Chinese after saving the language.'] },
        { id: 'navigation-list-header-glass', title: 'Chat list header glass', platforms: ['iOS', 'macOS'], checks: ['At the top, the first row clears the header. On iOS the status bar, controls and list share the original pane color until rows scroll behind the header. Scroll colored avatars underneath: the blur runs behind the controls and status bar without a seam. Scroll back to the top and pull down; the original color returns and stays. Check the main and Archived lists.'] },
        { id: 'navigation-list-tab-drag-ios', title: 'Drag between conversation tabs — iPhone and iPad', platforms: ['iOS'], checks: ['Drag across uneven tabs. The glass capsule follows your finger; the list changes only when you lift it. Drag down and release to cancel. A normal tap still selects a tab.'] },
        { id: 'navigation-list-tab-drag-macos', title: 'Drag between conversation tabs — macOS', platforms: ['macOS'], checks: ['Click and drag across tabs, then release. The glass follows the pointer and the list switches on release. Drag vertically away to cancel; clicks and keyboard selection still work.'] },
        { id: 'navigation-list-pagination-refresh', title: 'List loading — iPhone and iPad', platforms: ['iOS'], checks: ['Pull slowly: segments fill below the header and recede on a short pull. A full pull refreshes without a second spinner or gap. The scroll indicator stays below the header.', 'While reconnecting, loading requests or paging, press Command-R or return from the background. Check for one spinner on the visible list, including Archived.', 'Rows appear as available. Retry a failed page. New messages move the correct chat to the top.'] },
        { id: 'navigation-list-pagination-refresh-macos', title: 'List loading — Mac', platforms: ['macOS'], checks: ['Pull, press Command-R or return from the background while reconnecting, loading requests or paging. Check for one spinner under the header, including during transitions to and from Archived.', 'Rows appear as available. Retry a failed page. New messages move the correct chat to the top.'] },
        { id: 'navigation-chat-people-search', title: 'Global search — iPhone and iPad', platforms: ['iOS'], checks: ['Search replaces the list header. Close restores the list and scroll position.', 'Search for a known chat, person, and message. Open each result and check that the message opens at the match. Invitation codes and links show only ordinary search results.', 'Combine From, In, Has, and Date without keywords. Only Messages is selectable while a filter is active. Check Link and Attachment separately, and load more if available.', 'The category bar follows the docked keyboard. Clear keeps Search open. Choosing a Chinese input candidate does not submit.', 'Relaunch to check that the latest 20 submitted terms remain for the same account and server. Remove one term, then clear the list; neither comes back after relaunch.'] },
        { id: 'navigation-global-search-mock-macos', title: 'Global search — macOS', platforms: ['macOS'], checks: ['Command-K opens or refocuses Search without clearing text. Close and Escape restore the conversation list.', 'Search for a known chat, thread, person, and message. Open each result and check that the message opens at the match. Invitation codes and links show only ordinary search results.', 'Combine filters, change the message sort order, and load more if available. Verify a narrow sidebar, both Chinese languages, and a query with no results.', 'Return records a recent without closing Search. The latest 20 terms survive relaunch and are separate for each account and server. Clearing history also clears it in other open windows.'] },
        { id: 'navigation-search-pickers-ios', title: 'Search filter pickers — iPhone and iPad', platforms: ['iOS'], checks: ['Choose and clear a Has option. Switch between From and To, including when the dates are in different months. The highlight moves, but the calendar stays below both rows and keeps its month. Check the shaded range and disabled future dates. Done keeps the dates; Cancel keeps the previous selection.', 'Open Date with the keyboard visible and hidden. The keyboard stays hidden in Date and only returns if it was visible before opening. Check Done, Cancel, and swipe to dismiss.'] },
        { id: 'navigation-search-pickers-macos', title: 'Search filter pickers — macOS', platforms: ['macOS'], checks: ['Has matches the Date capsule and chevron. Open Has, choose a filter, then reopen it and clear the selection.', 'In the Date popover, switch between From and To. The highlight moves, but the calendar stays below both rows and keeps its month. Future dates cannot be chosen. Closing the popover keeps selected dates.', 'Open Date from the chip or token. The search field gives up keyboard focus until Date closes, then regains it only if it had focus before opening.'] },
        { id: 'navigation-search-tokens-ios', title: 'Search field tokens — iPhone and iPad', platforms: ['iOS'], checks: ['Add Has and Date in either order: tokens appear before the query, and a date range uses one token. In a narrow window, swipe to reveal earlier tokens.', 'Tap a token to select it and again to edit. At the start of the query, press Backspace to select, then press it again to remove. Clear removes all tokens and text.'] },
        { id: 'navigation-search-tokens-macos', title: 'Search field tokens — macOS', platforms: ['macOS'], checks: ['Add Has and Date: compact blue tokens appear before the query. Narrow the sidebar and check that the end of the field stays visible.', 'Click a token twice to edit. At the start of the query, use Backspace and the arrow keys to select tokens, Escape to deselect, and Delete or Backspace to remove. Clear removes all tokens and text.'] },
        { id: 'navigation-search-from-ios', title: 'Search by sender — iPhone and iPad', platforms: ['iOS'], checks: ['Tap From. The field inserts from:@ and lists people below the filter row. Suggestions show the profile photo or initials if no photo is available.', 'Type part of a name or username and choose a person. The sender token replaces the prefix and keeps other keywords intact.'] },
        { id: 'navigation-search-from-macos', title: 'Search by sender — macOS', platforms: ['macOS'], checks: ['Click From or type from:@. Suggestions show the profile photo or initials if no photo is available.', 'Use the arrow keys and Return or Tab to choose a sender. Escape dismisses suggestions and keeps the text.'] },
        { id: 'navigation-search-in-ios', title: 'Search within a conversation — iPhone and iPad', platforms: ['iOS'], checks: ['Tap In. The field inserts in:# at the caret. Type des and check for a group, a direct message, and a thread. Pick a suggestion and check that the In token keeps existing keywords and any From token.'] },
        { id: 'navigation-search-in-macos', title: 'Search within a conversation — macOS', platforms: ['macOS'], checks: ['Click In or type in:#. Use the arrow keys and Return or Tab to pick a group, direct message, or thread. Escape leaves the text in the field. Select the In token twice to choose a different conversation.'] },
        { id: 'navigation-archive-confirmation', title: 'Archive and unarchive', platforms: ['iOS', 'macOS'], checks: ['Chats and threads; confirm, cancel and failure.'] },
        { id: 'navigation-visible-read-progress', title: 'Mark visible messages as read — iOS', platforms: ['iOS'], checks: ['In a chat and a thread, scroll through unread history. Only messages whose bottom edge reaches above the composer become read, after a one-second pause or immediately on Back or switching conversations.', 'At the latest message, reads are immediate on open, jump to bottom, and following an arrival. A partially shown long message and a page with more recent history do not count as reaching the latest.', 'Cover the chat with a sheet or background the app before the pause ends: do not send a read until the timeline is visible again. Back from a canceled swipe must not send early.'] },
        { id: 'navigation-visible-read-progress-macos', title: 'Mark visible messages as read — macOS', platforms: ['macOS'], checks: ['Scroll through a chat and a thread, including a long message behind the composer. History reads wait for a one-second pause; switching chats, opening a thread, or returning to the list immediately sends only the newest seen message end.', 'Open or jump to the latest message and follow a new arrival: visible message ends become read immediately. The end of a history page is not the latest.', 'Cover the timeline with a sheet or switch windows before the pause ends. The background window does not send reads; returning resumes read tracking. Reading messages never clears unseen reaction indicators.'] }
      ]
    },
    {
      id: 'composer',
      title: 'Composer and drafts',
      tests: [
        { id: 'composer-text-submit', title: 'Send text', platforms: ['iOS', 'macOS'], checks: ['Multiline, emoji, empty input, repeated Send and keyboard behavior.'] },
        { id: 'composer-keyboard-ios', title: 'Chat keyboard — iPhone and iPad', platforms: ['iOS'], checks: ['On iPad, open a chat from the list, then repeat in a thread. Switch between docked and floating while typing, then dismiss and reopen the floating keyboard. Only the docked keyboard raises the composer and newest messages. Focus and the draft survive the switch.', 'Drag the floating keyboard across the conversation and sidebar, including near the top and bottom. The chat stays put in both a narrow iPad window and the two-pane layout. In light appearance, the surfaces still reach the bottom edge behind the home indicator.', 'On iPhone, the docked keyboard raises the composer. Swipe it down from the timeline and check that the composer follows it.'] },
        { id: 'composer-draft-scope-durability', title: 'Drafts', platforms: ['iOS', 'macOS'], checks: ['Text, reply, attachments and compression survive navigation/relaunch in their own chat or thread.'] },
        { id: 'composer-ime-formatting', title: 'Chinese input and formatting', platforms: ['iOS', 'macOS'], checks: ['Choosing a Chinese input suggestion must not send the message.', 'Bold/italic shortcuts, selection and Undo.'] },
        { id: 'composer-attachment-editor', title: 'Attachment editor', platforms: ['iOS', 'macOS'], checks: ['Add, remove, reorder, caption, reply, cancel and Send.', 'Keyboard and long captions keep controls reachable.'] },
        { id: 'composer-pending-edit-remove', title: 'Pending messages', platforms: ['iOS', 'macOS'], checks: ['Edit/save/cancel, Retry and Remove from Outbox; ordinary drafts stay intact.', 'Switch from a published-message edit to a pending edit while offline; cancel restores the ordinary draft and attachments.'] }
      ]
    },
    {
      id: 'rich-messages',
      title: 'Message rendering',
      tests: [
        { id: 'rich-markdown-grammar', title: 'Markdown', platforms: ['iOS', 'macOS'], checks: ['Bold, italic, strike, code, lists and links.', 'Unsupported markup stays literal.'] },
        { id: 'rich-spoilers-code', title: 'Spoilers and code blocks', platforms: ['iOS', 'macOS'], checks: ['Reveal spoiler text; hidden text cannot be selected or copied.', 'Code highlighting, sideways scrolling, and Copy without changing spaces or line breaks.'] },
        { id: 'rich-mentions-identities', title: 'Mentions and system links', platforms: ['iOS', 'macOS'], checks: ['Suggestions, display names, profile links and system-message targets.', 'Mention backgrounds stay vertically centered on their text, including Chinese names, emoji, larger text and wrapped lines.', 'Deleted or inaccessible targets.'] },
        { id: 'rich-everyone-mention-ios', title: 'Everyone mentions — iOS', platforms: ['iOS'], checks: ['In a group as an admin, type @all and tap Everyone. Send, edit and add it to a photo caption or a forward comment. Adding Everyone again moves it instead of duplicating it.', 'Direct messages, threads and ordinary members do not offer Everyone. Code and plain @Everyone do not alert the group. An active mention appears in the message, list, quotes and Copy, without a profile link. Check both Chinese languages.'] },
        { id: 'rich-everyone-mention-macos', title: 'Everyone mentions — macOS', platforms: ['macOS'], checks: ['In a group as an admin, type @all. Return or Tab does not pick Everyone until an arrow key selects it. Send, edit and add it to a photo caption or a forward comment.', 'Direct messages, threads and ordinary members do not offer Everyone. Check that code stays literal and that a recipient can jump to an active mention from the unread mention badge. Check both Chinese languages.'] },
        { id: 'rich-backend-link-previews', title: 'Link previews', platforms: ['iOS', 'macOS'], checks: ['Enable/disable, three-preview limit, draft restore and editing.', 'Ready, pending and unavailable previews do not delay Send.'] },
        { id: 'rich-reactions-search-details', title: 'Reactions', platforms: ['iOS', 'macOS'], checks: ['Add/remove, emoji search, skin tones, recent emoji, counts and the list of people who reacted.', 'Reaction limits and permission changes.'] }
      ]
    },
    {
      id: 'message-actions',
      title: 'Message actions',
      tests: [
        { id: 'actions-copy-reply-menu', title: 'Menu, Copy and Reply', platforms: ['iOS', 'macOS'], checks: ['All menu pages are reachable; Copy uses mention names instead of user IDs.', 'Open the message quoted in a reply; cancel a reply without losing typed text.'] },
        { id: 'actions-published-edit', title: 'Edit messages', platforms: ['iOS', 'macOS'], checks: ['Text and image captions, including images with no caption; save and discard.', 'Save locks input; success restores the ordinary draft and attachments, while failure retains the edit for Retry.', 'New speaking restrictions hide the editor without losing its text; lifting them restores it.', 'iOS: caption-only edits keep image and file attachments in order after reopening the chat and on another client; removing some or all media removes only that selection.', 'macOS: caption-only edits from the menu or last-message shortcut keep image and file attachments in order after reopening the chat and on another client; removing some or all media removes only that selection.'] },
        { id: 'actions-single-recall', title: 'Recall a message', platforms: ['iOS', 'macOS'], checks: ['Confirm/cancel, own/admin permissions and failure.', 'Peer, quotes and previews update.'] },
        { id: 'actions-selection-bulk-recall', title: 'Selection and bulk recall', platforms: ['iOS', 'macOS'], checks: ['Select to here, scroll boundaries, 100-message limit and batch deletion.', 'Cancel and failure preserve selection.'] },
        { id: 'actions-forward-modal', title: 'Forward', platforms: ['iOS', 'macOS'], checks: ['Single/merged messages and whole threads to chats, threads or Saved Messages.', 'Cancel leaves the source chat, selection and both drafts unchanged.'] },
        { id: 'actions-forwarded-sidebar-macos', title: 'Switch chats from forwarded records — macOS', platforms: ['macOS'], checks: ['Open nested forwarded records. Back pops only one level. Select another sidebar chat; its highlight and timeline replace the records.', 'Select the source chat again from its records; its scroll position and draft are unchanged.', 'Repeat from a pinned reply or system-message link.'] },
        { id: 'actions-forwarded-sidebar-ipad', title: 'Switch chats from forwarded records — iPad', platforms: ['iOS'], checks: ['In split view, open nested forwarded records. Back pops only one level. Select another sidebar chat; its highlight and timeline replace the records.', 'Select the source chat again from its records; its scroll position and draft are unchanged.', 'Repeat from a pinned reply or system-message link.'] },
        { id: 'actions-forward-preview-ios', title: 'Forward preview — iPhone', platforms: ['iOS'], checks: ['Full-height picker pushes to a half-height preview only when content fits; long previews stay full-height.', 'A manually chosen sheet height is retained; Back pops to the picker and preserves the comment.', 'Centered title, bordered outgoing preview and name-only destination row; comment follows content without a blank gap.', 'Preview matches the outgoing message; open merged records and read-only quotes.', 'View recent destination messages without leaving the panel or marking them read.', 'Chinese text composition; after Language Save, check Simplified and Traditional Chinese.', 'Sending disables all controls and dismissal; Retry sends no duplicate forward or comment.', 'Replacement consent updates the preview before sending; check light and dark appearance.'] },
        { id: 'actions-forward-preview-ipad', title: 'Forward preview — iPad', platforms: ['iOS'], checks: ['Centered picker and preview; the sheet grows with the preview up to about 80% of the available height, without a blank gap before the comment.', 'Check portrait, landscape and narrow multitasking windows. Only oversized message previews scroll; the destination and Send stay visible.', 'Push/pop, recent destination messages, comment retention and Chinese text composition.', 'Sending disables all controls; failure retains target/comment; Retry does not duplicate delivery.', 'Check both Chinese languages after Language Save, larger text, light and dark appearance.'] },
        { id: 'actions-forward-preview-macos', title: 'Forward preview — macOS', platforms: ['macOS'], checks: ['Choosing a destination slides the preview in from the trailing edge; Back slides the picker back from the leading edge. The same sheet resizes smoothly without spilling beyond its edges. Reduce Motion skips both animations.', 'The sheet stays approximately 420 points wide. Check short, medium, and tall messages: height follows the content up to about 80% of the source window, then only the message preview scrolls.', 'Resize the source window; the sheet remains within bounds and the destination and Send stay visible.', 'Circular glass Back and Close buttons, centered title, bordered outgoing preview and name-only destination row.', 'Recent messages, comment retention on Back, and Chinese text composition.', 'Sending disables all controls; failure retains target/comment; Retry does not duplicate delivery.', 'Check both Chinese languages after Language Save, larger text, light and dark appearance.'] }
      ]
    },
    {
      id: 'attachments-audio',
      title: 'Media, files and voice',
      tests: [
        { id: 'media-acquire-compress', title: 'Photos and videos', platforms: ['iOS', 'macOS'], checks: ['Compression on/off, animation, transparency, order, limits and failed uploads.'] },
        { id: 'media-ordinary-files', title: 'Files', platforms: ['iOS', 'macOS'], checks: ['Send, caption, download, open, export and Retry.', 'Original filename and bytes preserved.'] },
        { id: 'media-ios-camera', title: 'Camera', platforms: ['iOS'], checks: ['Capture from composer and attachment preview; cancel, permission denial and recovery.'] },
        { id: 'media-record-voice', title: 'Voice recording', platforms: ['iOS', 'macOS'], checks: ['Record, lock where available, preview, discard and Send.', 'Microphone denial and interruptions.'] },
        { id: 'media-image-video-viewer', title: 'Media viewer', platforms: ['iOS', 'macOS'], checks: ['Gallery, zoom, animation, video progress/playback, save/export and Retry.', 'Cached media reopens offline.'] },
        { id: 'media-image-copy-ios', title: 'Copy and share images', platforms: ['iOS'], checks: ['More > Copy, More > Share > Copy and iPad Cmd+C copy the full-size image without closing the viewer; animated images retain their original animation in compatible apps.', 'Share opens correctly on iPhone and iPad; dismissing it returns to the viewer.', 'An uncached image downloads or shows an error, never copies a thumbnail; videos and unavailable images cannot be copied.', 'Paging, closing or attachment removal during a download cannot copy the old image.'] },
        { id: 'media-image-copy-macos', title: 'Copy images', platforms: ['macOS'], checks: ['Cmd+C, Edit > Copy and More > Copy copy the full-size image without closing the viewer, including when a viewer button has focus.', 'Animated images retain their original animation in compatible apps; bitmap-only apps receive a full-size still image.', 'An uncached image downloads or shows an error, never copies a thumbnail; videos and unavailable images cannot be copied.', 'Paging, closing or attachment removal during a download cannot copy the old image.'] },
        { id: 'media-persistent-voice-player', title: 'Voice playback', platforms: ['iOS', 'macOS'], checks: ['Seek, speed, pause/resume, source navigation and one active player.', 'Navigation, interruptions and sign-out.'] },
        { id: 'media-unavailable-ios', title: 'Unavailable attachments', platforms: ['iOS'], checks: ['Images, videos, files and voice with unavailable state show a placeholder without loading, playback, save or export.', 'Gallery navigation retains unavailable slots; compact previews keep their captured media type.', 'Availability refreshes on reads, without expiry timers or polling; refreshed viewer metadata replaces cached media with a placeholder.', 'Editing retains unavailable attachments unless removed; media browsing shows available items only.', 'Saved and forwarded reads resolve current shared media state; recalling one message leaves other references usable.'] },
        { id: 'media-unavailable-macos', title: 'Unavailable attachments', platforms: ['macOS'], checks: ['Images, videos, files and voice with unavailable state show a placeholder without loading, playback, save or export.', 'Gallery navigation retains unavailable slots; compact previews keep their captured media type.', 'Availability refreshes on reads, without expiry timers or polling; refreshed viewer metadata replaces cached media with a placeholder.', 'Editing retains unavailable attachments unless removed; media browsing shows available items only.', 'Saved and forwarded reads resolve current shared media state; recalling one message leaves other references usable.'] }
      ]
    },
    {
      id: 'history-threads-search',
      title: 'History, threads and search',
      tests: [
        { id: 'history-window-pagination', title: 'Timeline loading', platforms: ['iOS', 'macOS'], checks: ['Initial placeholders, older/newer pages, live updates and Retry.', 'Scroll position, resize and jump to latest.'] },
        { id: 'history-chat-message-search', title: 'Message search', platforms: ['iOS', 'macOS'], checks: ['Query validation, sorting, paging, empty/error states and Retry.', 'Open/highlight chat or thread results; Back retains search.'] },
        { id: 'history-thread-create-participants', title: 'Threads and participants', platforms: ['iOS', 'macOS'], checks: ['Create/open threads, send replies and check reply counts.', 'Return to the original message; load more participants and open their profiles.'] },
        { id: 'history-thread-discovery-subscriptions', title: 'Thread discovery and subscriptions', platforms: ['iOS', 'macOS'], checks: ['Browse all chat threads, including unsubscribed ones.', 'Subscribe, archive/unarchive, paging and Retry.'] },
        { id: 'history-chat-attachment-browser', title: 'Media and file browser', platforms: ['iOS', 'macOS'], checks: ['Images, videos and files; independent paging and errors.', 'Locate Message opens the correct chat/thread; Back retains position.'] }
      ]
    },
    {
      id: 'pins-saved-activity',
      title: 'Pins, saved messages and activity',
      tests: [
        { id: 'pins-shared-permissions', title: 'Pins', platforms: ['iOS', 'macOS'], checks: ['Pin/unpin, header and full list.', 'DM participant and group-admin permissions; live role changes.'] },
        { id: 'saved-capture-and-page', title: 'Saved Messages', platforms: ['iOS', 'macOS'], checks: ['Save/remove text, media and forwarded records; collection paging and details.'] },
        { id: 'saved-source-loss-status-failure', title: 'Saved copies after source changes', platforms: ['iOS', 'macOS'], checks: ['Saved copies stay readable after the original is edited, recalled, or no longer accessible.', 'Go to Source opens the original when allowed; Retry recovers failed saved-status loading.'] },
        { id: 'activity-mentions-reactions-receipts', title: 'Unread activity and online status', platforms: ['iOS', 'macOS'], checks: ['Mention/reaction buttons open the right message; check unread badges, read receipts and online/last-seen status.', 'When someone hides their status or receipts, previously shown information disappears.'] },
        { id: 'activity-account-unread-ios', title: 'Unread badges and read sync — iOS', platforms: ['iOS'], checks: ['With unread chats beyond the loaded list, compare the app icon with a push badge. Toggle Show unread message count: muted mentions and reactions count once per chat only in conversation mode.', 'Check the active tab, numeric Archive entry, and Back from a chat, its thread, and Archive. VoiceOver announces mention and reaction flags without claiming a number.', 'Reconnect after reading offline or changing unread state on a second device; later messages and new reactions stay unread. Recall a message, expire a timed mute, and switch accounts; no old badge or receipt remains.'] },
        { id: 'activity-account-unread-macos', title: 'Unread badges and read sync — macOS', platforms: ['macOS'], checks: ['With unread chats beyond the loaded list, compare the Dock badge with a push badge, including after closing all windows. Toggle Show unread message count and verify muted mentions and reactions count once per chat only in conversation mode.', 'Open different chats in two windows. Check each Back and the active tab and Archive entry; Back always excludes its own parent chat. VoiceOver announces attention flags without claiming a number.', 'Reconnect after reading offline or changing unread state on a second device; later messages and new reactions stay unread. Recall a message, expire a timed mute, and switch accounts; no old badge or receipt remains.'] }
      ]
    },
    {
      id: 'stickers',
      title: 'Stickers',
      tests: [
        { id: 'stickers-send-favorite-pack', title: 'Send, favorite and subscribe', platforms: ['iOS', 'macOS'], checks: ['Send without consuming drafts; pack preview, favorites and subscribe/unsubscribe.'] },
        { id: 'stickers-discovery-search-pages', title: 'Discover stickers', platforms: ['iOS', 'macOS'], checks: ['Composer/Settings entries, Trending/Popular, search, paging and Retry.'] },
        { id: 'stickers-owned-pack-management', title: 'Manage owned packs', platforms: ['iOS', 'macOS'], checks: ['Create, rename, upload, reorder, remove and delete.', 'Add an eligible message image to a pack.'] },
        { id: 'stickers-render-preferences-fencing', title: 'Sticker playback and preferences', platforms: ['iOS', 'macOS'], checks: ['Animation, scroll/reuse, load failure, auto-sort and Quick Reactions.', 'Account changes do not reuse old content.'] }
      ]
    },
    {
      id: 'social',
      title: 'Profiles and friends',
      tests: [
        { id: 'social-profile-entry-return', title: 'Profiles', platforms: ['iOS', 'macOS'], checks: ['Chat, avatar, mention and member entries; Message, Forum Profile and Copy ID.', 'Open a profile from a message when the sender does not appear in directory search. Back preserves the conversation.'] },
        { id: 'social-request-submit-policies', title: 'Send friend requests', platforms: ['iOS', 'macOS'], checks: ['Direct, verification message, question and forbidden policies.', 'Validation, duplicate submission and Retry.'] },
        { id: 'social-request-inbox-history', title: 'Friend request history', platforms: ['iOS', 'macOS'], checks: ['History shows sent, resolved and archived incoming requests, not the pending inbox.', 'Archived incoming requests can still be accepted or rejected; no Archive action remains.', 'Full verification details, concurrent decisions and Retry.'] },
        { id: 'social-pending-requests-ios', title: 'Pending friend requests', platforms: ['iOS'], checks: ['Messages and Friends pin pending incoming requests above conversations, newest first, without time, unread badge or request count.', 'Avatar, name and question/answer or message subtitle; independent Accept, Reject and Archive actions do not open the profile.', 'Row tap opens the peer profile with full verification details; Accept reveals the new conversation and Archive moves the request to history.', 'Events, pull-to-refresh and foreground return reflect decisions from another device; outgoing and resolved requests stay out of the inbox.', 'Groups, Threads, Archived and all badge totals stay unchanged; narrow layouts, larger text and both Chinese languages remain usable.'] },
        { id: 'social-pending-requests-macos', title: 'Pending friend requests', platforms: ['macOS'], checks: ['Messages and Friends pin pending incoming requests above conversations, newest first, without time, unread badge or request count.', 'Avatar, name and question/answer or message subtitle; independent Accept, Reject and Archive actions do not open the profile.', 'Row tap opens the peer profile with full verification details; Accept reveals the new conversation and Archive moves the request to history.', 'Events, Refresh and foreground return reflect decisions from another device; outgoing and resolved requests stay out of the inbox.', 'Groups, Threads, Archived and all badge totals stay unchanged; compact sidebar, larger text and both Chinese languages remain usable.'] },
        { id: 'social-request-loading-order', title: 'Friend request loading order', platforms: ['iOS', 'macOS'], checks: ['With an archived conversation present, open Messages or Friends while requests load. The loading indicator or Retry row appears above Archived; pending requests stay in their usual list position.'] },
        { id: 'social-remove-block-index', title: 'Remove and block', platforms: ['iOS', 'macOS'], checks: ['Remove friend, block/unblock, confirmations and Blocked Users list.', 'Relationship changes update both clients.'] },
        { id: 'social-peer-privacy-overrides', title: 'Per-friend privacy', platforms: ['iOS', 'macOS'], checks: ['Change who can see read receipts and online status for one friend; changes save immediately.', 'Check account defaults when no friend-specific choice is set, and recovery after a failed save.'] }
      ]
    },
    {
      id: 'groups',
      title: 'Groups',
      tests: [
        { id: 'groups-create-edit-identity', title: 'Edit group identity', platforms: ['iOS', 'macOS'], checks: ['Edit the name, description and avatar; check validation, discard and Retry.'] },
        { id: 'groups-invite-management', title: 'Manage invitations', platforms: ['iOS', 'macOS'], checks: ['Invite types, expiry, selectors, copy/share and revoke.', 'Draft retention and admin permissions.'] },
        { id: 'groups-invite-preview-join', title: 'Join by invitation', platforms: ['iOS', 'macOS'], checks: ['Code, link and invite card; preview before Join.', 'Expired, revoked, restricted and already-member states.'] },
        { id: 'groups-member-management', title: 'Members and roles', platforms: ['iOS', 'macOS'], checks: ['Search, paging, profiles, promote/demote and removal.', 'Owner/admin/member boundaries and live permission changes.'] },
        { id: 'groups-speaking-and-account-ban', title: 'Speaking restrictions', platforms: ['iOS', 'macOS'], checks: ['Unrestricted, threads-only, replies-only, read-only, member rules and account bans.', 'Sends, edits, reactions, recall, forwarding and permission recovery.'] },
        { id: 'groups-membership-visibility-leave', title: 'Membership and announcements', platforms: ['iOS', 'macOS'], checks: ['Join/leave/removal, rejoin and live list updates.', 'Account/group announcement visibility and access loss.'] }
      ]
    },
    {
      id: 'settings-storage',
      title: 'Settings and storage',
      tests: [
        { id: 'settings-explicit-privacy-save', title: 'Account privacy', platforms: ['iOS', 'macOS'], checks: ['Read receipts and last-seen/online; Save, discard and Retry.', 'Leaving with unsaved changes asks what to do; leaving during Save cannot interrupt it.'] },
        { id: 'settings-friend-verification-save', title: 'Friend request policy', platforms: ['iOS', 'macOS'], checks: ['All policy modes, question validation, explicit Save and discard.'] },
        { id: 'settings-appearance-text-badges', title: 'Appearance', platforms: ['iOS', 'macOS'], checks: ['System/light/dark, message text sizes and badge colors.', 'Immediate updates and relaunch persistence.'] },
        { id: 'settings-conversation-preferences', title: 'Conversation preferences', platforms: ['iOS', 'macOS'], checks: ['Show/hide avatars and names, include threads in All, and change unread-count display.', 'Choices survive relaunch, stay with the correct account, and recover after a failed save.'] },
        { id: 'settings-diagnostics-ios', title: 'Export diagnostics — iPhone and iPad', platforms: ['iOS'], checks: ['Open Diagnostics in the last Settings section on iPhone and in the iPad split layout. Check the retention and privacy notice, with no log preview.', 'Cancel the system file picker, then export Chahua-Diagnostics.txt. Check for readable text, app and OS versions, and no message content or credentials. A failed export shows a localized alert.'] },
        { id: 'settings-diagnostics-macos', title: 'Export diagnostics — macOS', platforms: ['macOS'], checks: ['Select Diagnostics in its own section at the end of the Settings sidebar. Check the retention and privacy notice, with no log preview.', 'Cancel the system save dialog, then save Chahua-Diagnostics.txt. Check for readable text, app and OS versions, and no message content or credentials. A failed export shows a localized alert.'] },
        { id: 'settings-cache-history-clear', title: 'Clear history and media', platforms: ['iOS', 'macOS'], checks: ['Storage sizes, clear history and clear media separately.', 'Drafts/outbox survive; server messages remain.'] },
        { id: 'settings-reset-local-database', title: 'Reset local database', platforms: ['iOS', 'macOS'], checks: ['Cancel/confirm; history, drafts and unsent work cleared.', 'Session, server data and separate media cache retained.'] }
      ]
    },
    {
      id: 'notifications-links',
      title: 'Notifications and links',
      tests: [
        { id: 'notifications-device-permission', title: 'Device push', platforms: ['iOS', 'macOS'], checks: ['Enable/disable, system permission denial/recovery and debug status.', 'Opt-out survives relaunch.'] },
        { id: 'notifications-delivery-open-reply', title: 'Notification delivery and reply', platforms: ['iOS', 'macOS'], checks: ['Open notifications with the app visible, in the background, and fully closed; the right chat/thread opens.', 'Reply from the notification without losing drafts or changing send order.'] },
        { id: 'notifications-defaults-exceptions', title: 'Notification preferences', platforms: ['iOS', 'macOS'], checks: ['DM/group defaults, add/edit/remove exceptions, paging and Remove all.', 'Save/cancel and Retry.'] },
        { id: 'notifications-mute-deadlines', title: 'Mute', platforms: ['iOS', 'macOS'], checks: ['Mute temporarily or forever, customize, and Unmute; after temporary mute ends, the previous notification choice applies again.', 'Check translated end-time labels and recovery after failed changes.'] },
        { id: 'links-public-message-invitation', title: 'External links', platforms: ['iOS', 'macOS'], checks: ['Copy/open group message, thread and invitation links; running, cold and signed out.', 'Invalid/inaccessible targets.'] }
      ]
    },
    {
      id: 'offline-recovery',
      title: 'Offline and recovery',
      tests: [
        { id: 'offline-cold-cache-boundary', title: 'Offline launch', platforms: ['iOS', 'macOS'], checks: ['After signing in online, relaunch offline and open previously downloaded chats, threads and media.', 'Content not downloaded shows an offline message; reconnect loads it. First sign-in requires a connection.'] },
        { id: 'offline-enqueue-supported-actions', title: 'Offline sends', platforms: ['iOS', 'macOS'], checks: ['Queue supported text, replies, media, voice and stickers while offline.', 'Only previously allowed destinations can queue sends; queued messages survive relaunch and send after reconnecting.', 'Forwarding keeps its preview and comment until delivery is confirmed.'] },
        { id: 'recovery-fifo-retry-idempotency', title: 'Retry unsent messages', platforms: ['iOS', 'macOS'], checks: ['Messages send in order within each chat; a failed send does not block another chat.', 'Retry interrupted uploads/sends and restart the app: no duplicates, and server-requested retry delays are respected.'] },
        { id: 'recovery-replay-coverage-access', title: 'Missed updates', platforms: ['iOS', 'macOS'], checks: ['Reconnect loads missed messages, edits, recalls, membership and permission changes.', 'Missing history is not shown as complete; failed refresh can be retried, including on older supported servers.'] },
        { id: 'recovery-conversation-list-ios', title: 'Conversation list recovery — iOS', platforms: ['iOS'], checks: ['After changes on another device, reconnect: unread counts and read receipts update without losing previews; archived chats and threads move to the correct list.', 'Pull to refresh: existing rows stay visible until the replacement list is ready. Previously downloaded messages remain available.'] },
        { id: 'recovery-conversation-list-macos', title: 'Conversation list recovery — macOS', platforms: ['macOS'], checks: ['After changes on another device, reconnect: unread counts and read receipts update without losing previews; archived chats and threads move to the correct list.', 'Refresh the conversation list: existing rows stay visible until the replacement list is ready. Previously downloaded messages remain available.'] },
        { id: 'recovery-background-storage-session', title: 'Lifecycle and local work', platforms: ['iOS', 'macOS'], checks: ['Background/relaunch, session expiry and storage failures retain local work.', 'Confirmed sign-out purges it; Cancel does not.'] }
      ]
    },
    {
      id: 'platform-integrations',
      title: 'Platform features',
      tests: [
        { id: 'ios-share-extension', title: 'iOS share extension', platforms: ['iOS'], checks: ['Text, links, images and videos; destination, caption, compression and Send.', 'Failure/Retry, offline and signed-out states.'] },
        { id: 'macos-window-keyboard-paste-drop', title: 'Mac window and input', platforms: ['macOS'], checks: ['Resize, keyboard navigation, Escape, paste/drop, reorder and long captions.', 'Close/reopen retains drafts.'] },
        { id: 'macos-update-command', title: 'Mac updates', platforms: ['macOS'], checks: ['Check for Updates availability, cancel, failure, signed install and relaunch.'] }
      ]
    },
    {
      id: 'quality-release',
      title: 'Final checks',
      tests: [
        { id: 'quality-language-save-chinese', title: 'Languages', platforms: ['iOS', 'macOS'], checks: ['English, Simplified Chinese, Traditional Chinese and System Default.', 'Explicit Save/discard, relaunch, menus, errors and date labels.'] },
        { id: 'quality-accessibility-motion', title: 'Accessibility', platforms: ['iOS', 'macOS'], checks: ['VoiceOver, keyboard access, larger text, Reduce Motion and reachable controls.'] },
        { id: 'quality-bounded-device-performance', title: 'Performance and layout', platforms: ['iOS', 'macOS'], checks: ['Scroll long chats and media while new messages arrive; resize the window or rotate the device.', 'Check first load and reopening downloaded content: no freezes, wrong images, lost drafts or unexpected scroll jumps.'] },
        { id: 'release-review-evidence-cleanup', title: 'Review and cleanup', platforms: ['iOS', 'macOS'], checks: ['Review failures/blockers, export results and restore test-account settings.', 'Remove only disposable test data.'] }
      ]
    }
  ]
};
