# Apple client documentation

[Project overview](../README.md)

## Development

- [Environment setup and signing](setup.md)
- [Local checks, profiling builds, and Jenkins](development.md)
- [Design guidelines](design.md) — adaptive layout, macOS chrome, materials, circular controls, and platform interaction conventions.

## Product planning

- [PWA → Apple feature parity plan](pwa-parity-checklist.md) — source-reviewed iOS/macOS gaps, delivery order, and acceptance criteria.
- [Interactive Apple test plan](testplan/index.html) — separate iOS and macOS guided paths with per-test results, notes, and exports. See the [run instructions](testplan/README.md) to serve it locally.

## Architecture

- [Conversation timeline](arch/conversation-timeline.md) — grouping, receipts, delivery indicators, forwarding, unread activity, and image viewing.
- [Realtime messaging](arch/realtime-messaging.md) — transport lifecycle, event reconciliation, and read progress.
- [Outbound queue](arch/outbound-queue.md) — account-local drafts, media preparation, conversation FIFO, and authoritative send reconciliation.
- [Offline cache](arch/offline-cache.md) — planned: session start without network, account message cache, offline sending and background draining, weak-network policy.
- [Scrolling performance](arch/scrolling-performance.md) — list/timeline optimizations and Instruments trace collection.
- [Markdown rendering](arch/markdown-rendering.md) — supported syntax, native text layout, and spoiler behavior.
- [Notifications and sharing](arch/notifications-and-sharing.md) — notification preferences, camera capture, and incoming shares.
- [Explicit-save settings pages](arch/settings-editing.md) — staged edits, blue Save, native Back/swipe interception, discard confirmation, and save/error lifecycle.
- [Why SwiftUI is not ready for this complex chat scroll host](arch/swiftui-scroll-host-evaluation.md) — the native timeline-host decision.

## Backend API

The checked-in [OpenAPI specification](openapi.json) can be refreshed from:

```text
https://wchat.codetector.org/_api/api-docs/openapi.json
```

From this directory, run:

```bash
curl "https://wchat.codetector.org/_api/api-docs/openapi.json" -o openapi.json
```
