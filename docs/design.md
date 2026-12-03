# Design

[Documentation index](README.md) · [Development guide](development.md)

## Adaptive chat layout

Chat presentation follows available window width, not device identity. Below 768pt, iOS retains its compact navigation stack. At wider sizes the conversation list and timeline appear together; desktop rows use a denser presentation while iPad keeps touch-sized controls.

## macOS window chrome and sidebar

New macOS windows default to 1280×800pt, constrained per dimension to the main display's usable `visibleFrame` (excluding Dock and menu bar), subject to content minimums. This uses SwiftUI `defaultSize` (compatible with macOS 14) as an initial launch default only, never a forced resize or recenter: native frame restoration takes precedence over the default.

The main window retains a transparent native 52pt title band with its standard traffic lights. Only the toolbar background is hidden, not the toolbar itself; hiding the entire toolbar in a hidden-title-bar SwiftUI scene removes the window controls. The split layout extends to the top edge so there is no separate title-bar gap. No view moves, replaces, or asynchronously repositions the system buttons, and no custom draggable-area bridge is installed.

Account and creation actions live in the SwiftUI sidebar title row. The 26pt account avatar sits in a 32pt frame; the creation menu uses the shared circular header control. Ordinary 100pt leading padding reserves the traffic lights; trailing padding is 16pt. The content title row is 52pt tall followed by an 8pt search margin. These content controls sit beneath full-window overlays rather than above them in native toolbar items. iPhone and iPad retain their existing header presentation.

The sidebar title container remains the macOS default focus target, so opening or reopening a window does not automatically edit Search. Explicit search clicks/shortcuts and conversation-editor focus remain independent; no native first-responder reset steals user-initiated focus.

The macOS Friend Requests destination supplies the same content-layer account/Back header and a page title above its list. It hides the destination's automatic native Back item so rows and navigation controls do not overlap traffic lights in the edge-to-edge window. Returning restores the conversation-list header; iOS keeps its native navigation bar.

The macOS sidebar is full-height and defaults to 300pt wide, resizable to 340pt. It has no outer gaps, card corners, outline, or drop shadow: a tinted material and a 0.5pt trailing divider separate it from the conversation canvas.

Its native List rows retain 8pt outer horizontal insets, 10pt inner horizontal padding, 40pt avatars, a 10pt avatar/text gap, a 60pt minimum height, and 2pt trailing vertical spacing. Native row insets supply spacing rather than the iOS-only `listRowSpacing` API; accessibility content may increase row height.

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

The macOS conversation header and pinned strip float over the native timeline. Their measured heights contribute scrollable top clearance, so messages can pass behind the controls without hiding the oldest accessible content. The floating composer likewise contributes a native bottom inset. Its 44pt attachment, editor/sticker field, and microphone surfaces use 10pt gaps, 16pt side/bottom margins, and separate columns; the attachment menu uses a plain button style with its native menu indicator hidden.

## Chat information and user profiles

Chat information opens inward: a 340pt inspector and its gutters consume timeline space without changing the window size or minimum. When the detail area cannot retain a 440pt timeline alongside the inspector, information uses a fitted modal card. This also applies in compact-width iPad windows. Resizing between modal and sidebar retains the open-info intent; a sheet dismissal caused by widening is not a user Close action. Compact iPhone information keeps its existing navigation route.

On macOS, the inline inspector renders as a floating info panel: 16pt corners, tinted material, subtle outline/shadow, and 8pt top/bottom/right margins. It consumes 348pt without an additional inter-column gutter; the conversation bars provide their own 16pt clearance from the panel. The docked sidebar does not move or resize when information opens. Existing info-page content and actions are retained.

The Chat Info root shares its neutral surface, close/title header, identity, action tiles, privacy row, and attachment/thread controls between sidebar and modal. Native Back remains available on pushed privacy, edit, and invitation pages. macOS toolbar suppression is scoped to the modal environment only: an inline inspector must never hide the main window toolbar or traffic lights.

User profiles are always independent modal cards on macOS and iPad, including when opened from Chat Info, member lists, friend requests, saved/forwarded messages, or settings. A profile opened from a Chat Info modal layers above that modal instead of replacing its page. The compact profile retains its avatar/name/handle/group badge and Message, Forum Profile, and More actions; nonfriend requests, errors, and disclosures remain scrollable. Compact iPhone retains pushed profile navigation where it was previously used.

Profile Close clears the selection owned by its presenter, including profiles layered above Chat Info or settings. The card receives an explicit close action rather than asking its nested navigation stack to dismiss. Its compact Close label owns the full 44pt hit region; pushed iPhone profiles retain native Back navigation.

## Search

Conversation-list search discovers people and joined groups and matches active and archived conversation titles. It does not search message text across chats. In-chat message search remains a separate feature.

The macOS sidebar owns one persistent search input above both the conversation list and search results. Keep its position and dimensions unchanged when search activates; do not add another field to the results view. The trailing close control cancels search, including an empty query, and restores the retained list.

On macOS, the shell retains one message-search model for the selected chat, including when a result opens a thread. Search and Chat Info share one side-panel slot. Search uses the inspector's width when space permits and overlays the timeline when space is limited; closing it retains the query and results until the selected chat changes.

Compact iOS chat-list pulling reveals Search before arming refresh. The native scroll bridge owns drawer insets and row displacement; do not add a second SwiftUI spacer. Refresh holds the drawer open until the request completes without focusing the keyboard. Opening Search preserves the list underneath its results.

## Scrolling and input

The macOS chat timeline uses a small, auto-hiding native overlay scroller rather than a persistent scrollbar gutter. The sticker-pack strip suppresses its scrollbar with `.scrollIndicators(.never)`, including when macOS is set to always show scrollbars, so its 44pt tabs retain their full height. Over that strip only, discrete vertical mouse-wheel input scrolls horizontally; precise trackpad/Magic Mouse events and native horizontal wheel input retain AppKit handling. Input outside the strip is untouched.

macOS composer and caption editors route native media drops through the same attachment importer as Paste rather than inserting Finder filenames into the draft. Plain-text drops retain native text editing.

## Settings

macOS Settings uses an 880×680pt ideal sheet with a dense sidebar and dirty-only bottom Revert/Save bar. Regular-width iPad uses a 940×720pt ideal sheet with touch-sized sidebar rows and a persistent top-right Save that becomes blue only with changes. Compact iPhone keeps native pushed editors. Read Receipts uses macOS radio rows and iPad checkmarks; saving split-layout settings stays on the selected page. Sign out requires native confirmation on both platforms. See [Settings editing](arch/settings-editing.md) for draft protection and verification.
