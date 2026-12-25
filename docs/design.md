# Design

[Documentation index](README.md) · [Development guide](development.md)

## Adaptive chat layout

Chat presentation follows available window width, not device identity. Below 768pt, iOS retains its compact navigation stack. At wider sizes the conversation list and timeline appear together; desktop rows use a denser presentation while iPad keeps touch-sized controls.

On iOS in split layout, the sidebar surface extends to the window edges. A thin divider separates it from the conversation pane. Do not add an outer gap or round the sidebar corners.

## macOS window chrome and sidebar

New macOS windows default to 1280×800pt, constrained per dimension to the main display's usable `visibleFrame` (excluding Dock and menu bar), subject to content minimums. This uses SwiftUI `defaultSize` (compatible with macOS 14) as an initial launch default only, never a forced resize or recenter: native frame restoration takes precedence over the default.

The main window retains a transparent native 52pt title band with its standard traffic lights. Only the toolbar background is hidden, not the toolbar itself; hiding the entire toolbar in a hidden-title-bar SwiftUI scene removes the window controls. The split layout extends behind the title band in a window and respects the system's top safe area in full screen. No view moves or replaces the system buttons.

In a window, the conversation-list action sits at the trailing edge of the title band. Ordinary 100pt leading padding reserves the traffic lights. The account avatar and filter tabs sit below. In native full screen, move the action beside the tabs and omit the title band. The controls stay in the content layer, beneath full-window overlays.

The sidebar title container remains the macOS default focus target, so opening or reopening a window does not automatically edit Search. Explicit search clicks/shortcuts and conversation-editor focus remain independent; no native first-responder reset steals user-initiated focus.

The macOS Friend Requests destination has a content-layer Back button, account avatar, and page title. It hides the automatic native Back item to keep controls clear of the traffic lights. iOS keeps native navigation for this destination.

The macOS sidebar is full-height and defaults to 300pt wide, resizable to 400pt. It has no outer gaps, card corners, outline, or drop shadow: a tinted material and a 0.5pt trailing divider separate it from the conversation canvas.

Its native List rows retain 8pt outer horizontal insets, 10pt inner horizontal padding, 40pt avatars, a 10pt avatar/text gap, a 60pt minimum height, and 2pt trailing vertical spacing. Native row insets supply spacing rather than the iOS-only `listRowSpacing` API; accessibility content may increase row height.

## Conversation list header

On iPhone and full-screen iPad, the account avatar, grouped filter tabs, and conversation-list action share one row. The full-screen iPad sidebar starts at 390pt when there is space. In an iPad window, the action sits at the trailing edge of a separate row so it does not overlap the native window controls. The avatar and tabs sit below. Changing window modes does not reset a user-adjusted sidebar width.

The avatar opens Settings. The zoom-in icon opens conversation search directly. It does not change the conversation zoom.

On iOS, the chat-list header leaves the sidebar surface unchanged at rest. Once rows scroll behind the header, one continuous blur covers the controls and status bar. Pulling down from the top does not turn on the blur. The first row starts below the header.

The tabs share a glass capsule, with a smaller capsule for the current selection. Align unread and mention badges to the top trailing corner of each tab. Keep each badge within its own tab without reserving space beside the title or moving the title when the badge changes.

Dragging across the tabs moves a clear glass capsule over the labels. Change the list filter only on release. Dragging past a horizontal edge selects the end tab; dragging vertically away keeps the previous filter. Earlier system versions use a translucent capsule instead of Liquid Glass. Taps and keyboard selection remain available.

When a tab is tapped, the flat selection expands into a glass lens as it slides, then settles back into a flat selection. It expands around its center without shifting up or down. With Reduce Motion enabled, tab selection moves without animation.

## Surfaces and materials

Desktop floating controls use native Liquid Glass on macOS 26+, with shared SwiftUI surfaces and `NSGlassEffectView` for existing AppKit controls; earlier macOS releases retain material fallbacks. Do not layer custom opaque tint or an additional blurred backdrop beneath modern glass. Sidebar, inspector, and content-panel materials remain separate from floating-control glass. The existing conversation canvas color is retained.

## Circular controls and chips

### Circular navigation controls

Use one diameter per platform for standalone, icon-only Back, Close, and menu buttons in app headers and sheets. Use native navigation controls where available. In custom SwiftUI headers, use `CircularHeaderButton` for buttons and `CircularHeaderMenu` for menus. These render neutral glass, a centered glyph, and a circular hit area that matches the visible surface. Do not set a different diameter per screen or apply a second layer of native button padding around a sized circle.

| Platform | Circle and hit area |
| --- | ---: |
| macOS | 37 × 37 pt |
| iPhone and iPad | 44 × 44 pt |

The macOS reference is the Close button in Apple Contacts' New Contact sheet (74 pixels at 2×). The iPhone and iPad reference is the native UIKit navigation bar: icon-only Back and system Close both render on 44-point circles in iOS/iPadOS 27.2. These are Chahua's design sizes, not a claim that every Apple toolbar uses the same geometry. Compare the visible circle edge, not the shadow or an outer layout frame.

### Floating action buttons and chips

Icon-only floating action buttons, including Jump to Bottom, must be perfect circles: equal width and height with a circular outline, background, and clipping shape. Do not substitute a squircle or a continuous rounded rectangle.

Single-character chips must be circular. Keep longer chip content circular while it fits; otherwise grow only horizontally into a capsule with semicircular ends (corner radius = half the height). Never stretch the circle into an ellipse or use rounded-square ends.

Size these shapes from the actual content and padding, including localized text and larger text sizes. Use matching geometry for fills, borders, glass effects, and hit targets. Use explicit `Circle` or circular-style `Capsule` shapes for round controls and pills (a half-height radius on a continuous rounded rectangle is not equivalent), and reuse `RoundChipLayout` for content-sized SwiftUI chips rather than independently padding width and height.

## Conversation timeline and composer

Wide timelines cap bubbles at 620pt, use 24pt side padding, and retain the user's message text size.

The macOS conversation header and pinned strip float over the native timeline. In a split view, Thread Info shares the floating action capsule with the parent chat inspector, forwarding and subscription controls. Standalone thread pages keep their native toolbar item. Their measured heights contribute scrollable top clearance, so messages can pass behind the controls without hiding the oldest accessible content. The floating composer likewise contributes a native bottom inset. Its 44pt attachment, editor/sticker field, and microphone surfaces use 10pt gaps, 16pt side/bottom margins, and separate columns; the attachment menu uses a plain button style with its native menu indicator hidden.

On iPadOS 26 and later, a compact timeline in a window uses UIKit’s corner-aware margins to clear the system window controls. Back and the trailing controls keep their full touch targets, and the title is centered between them. The inset applies only to the header; full-screen iPad, iPhone, and split timelines retain their normal layout.

On iPad, the chat composer and timeline move up for a docked keyboard. A floating keyboard can cover the composer or messages, but it does not reserve space or move the chat. The timeline and sidebar still draw to the bottom edge. The composer stays above the home indicator and can still grow with the draft.

## Chat information and user profiles

Group creation uses a single name field with footer actions on Mac and navigation actions on iOS. Open Group Info on success and offer a first invitation. An empty conversation has a preview until a draft or message takes its place.

Group identity changes share one Save action and discard decision. Invitations open on existing links with pending reviews alongside them. Keep link creation separate from card delivery. Show expiry and eligibility on the link, provide separate code and link copy actions, and confirm the destination before sending.

Chat information opens inward: a 340pt inspector and its gutters consume timeline space without changing the window size or minimum. When the detail area cannot retain a 440pt timeline alongside the inspector, information uses a fitted modal card. This also applies in compact-width iPad windows. Resizing between modal and sidebar retains the open-info intent; a sheet dismissal caused by widening is not a user Close action. Compact iPhone information keeps its existing navigation route.

On macOS, the inline inspector renders as a floating info panel: 16pt corners, tinted material, subtle outline/shadow, and 8pt top/bottom/right margins. It consumes 348pt without an additional inter-column gutter; the conversation bars provide their own 16pt clearance from the panel. The docked sidebar does not move or resize when information opens. Existing info-page content and actions are retained.

The Chat Info root shares its neutral surface, close/title header, identity, action tiles, privacy row, and attachment/thread controls between sidebar and modal. Group management, members, permissions and invitation pages use local Back and Close controls in the macOS panel. iOS uses native Back on these pages. The group editor has one cancel control and one Save action for the name, description and photo. Leaving a dirty editor requires discard confirmation, and a failed save retains the draft. macOS toolbar suppression is scoped to the modal environment only: an inline inspector must never hide the main window toolbar or traffic lights.

User profiles are always independent modal cards on macOS and iPad, including when opened from Chat Info, member lists, friend requests, saved/forwarded messages, or settings. A profile opened from a Chat Info modal layers above that modal instead of replacing its page. Show distinct identity labels, UID and permitted presence once. Keep square action tiles directly below the identity and Copy ID inside More. Place Approve and Decline after the verification details. A pending outgoing request has one status. A failed profile load has a dedicated retry state. Compact iPhone retains pushed profile navigation where it was previously used.

On Mac, Manage Member and Speaking permissions keep Back and Close inside the card above the scrolling form. Back returns one level. Profile Close clears the selection owned by its presenter, including profiles layered above Chat Info or settings. The card receives an explicit close action rather than asking its nested navigation stack to dismiss. Its compact Close label owns the full 44pt hit region; pushed iPhone profiles retain native Back navigation.

## Search

Conversation-list Search replaces the account and tabs with a native field, and the search button with Close in the same position. The field occupies the same row as the account and tabs. In a window on iPad or Mac, Close stays in the action row clear of the window controls, with the field below. The existing list stays mounted and Close restores it. Command-K opens or refocuses Search on Mac; Escape closes it.

Conversation-list search finds the signed-in account's joined chats, people, and messages, including messages within threads. It does not search thread titles. The 20 most recent search terms are saved on the device for this account and server. Only submitted or used searches enter history; typing alone does not. Social Directory and in-chat message search remain separate.

All shows the full list when only one category has matches. When several categories match, it shows up to three results per category, with a See all action for sections that have more.

The From, In, Has, and Date chips sit in one horizontally scrolling row directly below the search field. Has filters for a link or any attachment. Date shows optional From and To dates above one shared calendar. Selecting From or To moves the highlight without moving the calendar or changing its displayed month. Confirm changes on iPhone and iPad; the Mac popover keeps selections as you pick them.

Opening Date from its chip or token releases focus from the search field. Closing Date restores focus only if the field had it before opening.

From inserts `from:@` at the caret and shows people below the filter row. Direct-message peers from loaded chats appear before typing; text after `@` searches the people directory. In inserts `in:#` and shows recently joined chats before typing, then searches joined groups and direct messages by name. Picking a suggestion replaces its prefix and text with a token and keeps the other keywords. Arrow keys move through suggestions, Return or Tab selects, and Escape leaves the prefix as plain text. From and In have no chevron; Has and Date keep theirs.

Filter selections appear as compact blue tokens before the keyword text and lock search to Messages until removed. Filters can be combined and used without keywords. Date uses one token and includes the full To day. When space is limited, leading tokens scroll out of view to keep the query visible. Tap a token to select it and tap again to edit it. Backspace at the start of the text selects the last token; Backspace again removes it. Clear removes both tokens and text.

On macOS, the shell retains one message-search model for the selected chat, including when a result opens a thread. Search and Chat Info share one side-panel slot. Search uses the inspector's width when space permits and overlays the timeline when space is limited; closing it retains the query and results until the selected chat changes.

The search category bar sits at the bottom of the sidebar, above the docked keyboard on iPhone and iPad. All, Messages, Chats, and People share a capsule. On systems with Liquid Glass, the selection lifts as it slides between tabs, then settles into the new tab. With Reduce Motion enabled, the selection moves without animation. Chats includes threads. The bar scrolls horizontally when the full labels do not fit. Pulling down on the conversation list still refreshes it without opening Search.

Only the visible conversation list shows loading progress. One spinner below the fixed controls covers connecting, loading conversations or friend requests, reading the next page, and refreshing. Keep available rows and the Archived shortcut in the list. Show Retry where a load failed. A busy action on one row stays on that row.

On iOS and iPadOS, the spinner fills one segment at a time as the user pulls down. A short pull clears it without refreshing. The native gesture holds the space during refresh; do not add a second gap. The scroll indicator starts below the header even though rows can pass behind it. On all platforms, Command-R and return from the background use the same progress position as a pull.

## Scrolling and input

The macOS chat timeline uses a small, auto-hiding native overlay scroller rather than a persistent scrollbar gutter. The sticker-pack strip suppresses its scrollbar with `.scrollIndicators(.never)`, including when macOS is set to always show scrollbars, so its 44pt tabs retain their full height. Over that strip only, discrete vertical mouse-wheel input scrolls horizontally; precise trackpad/Magic Mouse events and native horizontal wheel input retain AppKit handling. Input outside the strip is untouched.

macOS composer and caption editors route native media drops through the same attachment importer as Paste rather than inserting Finder filenames into the draft. Plain-text drops retain native text editing.

## Settings

macOS Settings uses an 880×680pt ideal sheet with a dense sidebar and dirty-only bottom Revert/Save bar. Regular-width iPad uses a 940×720pt ideal sheet with touch-sized sidebar rows and a persistent top-right Save that becomes blue only with changes. Compact iPhone keeps native pushed editors. Read Receipts uses macOS radio rows and iPad checkmarks; saving split-layout settings stays on the selected page. Sign out requires native confirmation on both platforms. See [Settings editing](arch/settings-editing.md) for draft protection and verification.
