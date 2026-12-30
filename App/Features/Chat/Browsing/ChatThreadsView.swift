import ChahuaAPI
import SwiftUI

/// Keep the displayed order, timestamps and opaque continuation together even
/// while another order is loading. A failed switch leaves that page usable.
struct ChatThreadsView: View {
    let store: ChatStore
    let chatID: String
    let isGroup: Bool
    let onOpenThread: (MessageResponse) -> Void
    var embedded = false
    var isActive = true
    @Environment(\.colorScheme) private var colorScheme
    @State private var roots: [MessageResponse] = []
    @State private var cursor: String?
    @State private var displayed = ThreadOrder.recent
    @State private var loaded = false
    @State private var request: Request?
    @State private var failed: Request?
    @State private var denied = false

    private struct Request: Equatable {
        let order: ThreadOrder
        var cursor: String?
    }

    var body: some View {
        Group {
            if embedded {
                LazyVStack(alignment: .leading, spacing: 12) {
                    sortControl
                    rows
                }
            } else {
                VStack(spacing: 0) {
                    sortControl.padding()
                    List { rows }
                }.navigationTitle("Threads")
            }
        }
        .onChange(of: isActive, initial: true) { _, active in
            if active && !loaded && request == nil && !denied {
                request = Request(order: displayed)
            }
        }
        .task(id: request) {
            if let request { await load(request) }
        }
        .onReceive(store.chatAccessInvalidations) { id in
            if id == chatID { revoke() }
        }
    }

    @ViewBuilder
    private var sortControl: some View {
        if !denied {
            Picker(
                "Sort Threads",
                selection: Binding(
                    get: { request?.order ?? displayed },
                    set: { order in
                        guard order != (request?.order ?? displayed) else { return }
                        failed = nil
                        request = loaded && order == displayed ? nil : Request(order: order)
                    })
            ) {
                Text("Recently Active").tag(ThreadOrder.recent)
                Text("Most Replies").tag(ThreadOrder.mostReplies)
                Text("Newest").tag(ThreadOrder.newest)
            }
            .labelsHidden().pickerStyle(.segmented)
        }
    }

    @ViewBuilder
    private var rows: some View {
        if let failed, failed.cursor == nil {
            Button("Couldn’t load threads. Retry") { request = failed }
        }
        ForEach(roots, id: \.id) { root in
            Button {
                onOpenThread(root)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if isGroup, let activity = root.threadInfo?.activity {
                            ThreadHeatBadge(activity: activity)
                        }
                        ThreadReplyCount(count: root.threadInfo?.replyCount ?? 0)
                        Spacer(minLength: 4)
                        if let date = displayed == .newest
                            ? root.createdAt : root.threadInfo?.lastReply?.createdAt
                        {
                            Text(date, format: .dateTime.month().day().hour().minute())
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    ThreadExcerpt(preview: root.replyPreview, isGroup: isGroup)
                    if let reply = root.threadInfo?.lastReply {
                        ThreadExcerpt(preview: reply, isGroup: isGroup, secondary: true)
                    }
                }
                .padding(embedded ? 14 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background {
                    if embedded {
                        RoundedRectangle(cornerRadius: 18)
                            .fill(ChahuaTheme.ChatBubble.incomingBackground(for: colorScheme))
                    }
                }
            }
            .buttonStyle(.plain)
        }
        if denied {
            Text("This thread is no longer available.").foregroundStyle(.secondary)
        } else if request != nil {
            ProgressView("Loading threads…")
        } else if let failed, failed.cursor != nil {
            Button("Couldn’t load threads. Retry") { request = failed }
        } else if loaded && roots.isEmpty {
            Text("No threads in this chat").foregroundStyle(.secondary)
        } else if let cursor {
            Button("Load More") { request = Request(order: displayed, cursor: cursor) }
        } else if loaded {
            Text("All threads loaded").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func revoke() {
        denied = true
        request = nil
        failed = nil
        roots = []
        cursor = nil
    }

    private func load(_ target: Request) async {
        failed = nil
        do {
            let page = try await store.browseChatThreads(
                chatID: chatID, order: target.order, cursor: target.cursor)
            guard !Task.isCancelled, request == target else { return }
            if target.cursor == nil {
                roots = page.threads
            } else {
                // A new reply can move a root across the server boundary.
                var known = Set(roots.lazy.map(\.id))
                for root in page.threads where known.insert(root.id).inserted { roots.append(root) }
            }
            cursor = page.nextCursor
            displayed = target.order
            loaded = true
        } catch {
            guard !Task.isCancelled, request == target else { return }
            switch error {
            case APIError.http(401, _), APIError.http(403, _), APIError.http(404, _),
                APIError.http(410, _),
                APIError.invalidResponse(401), APIError.invalidResponse(403),
                APIError.invalidResponse(404),
                APIError.invalidResponse(410), APIError.invalidToken:
                revoke()
                return
            default: failed = target
            }
        }
        request = nil
    }
}

struct ThreadExcerpt: View {
    let preview: MessagePreview?
    let isGroup: Bool
    var secondary = false
    @Environment(\.conversationDisplayValues) private var display

    var body: some View {
        if let preview, !preview.isDeleted {
            if isGroup && display.hidesGroupPreview(preview) {
                Text("[Blocked message]").foregroundStyle(.secondary)
            } else {
                MessageSummaryText(
                    preview, fontSize: secondary ? 13 : 15,
                    color: secondary ? .secondary : .primary,
                    prefix: (preview.sender.name
                        ?? AppLanguage.localized("User \(preview.sender.uid)")) + ": ",
                    boldPrefix: true, fallback: AppLanguage.localized("Message"))
            }
        } else {
            Text("Original message deleted").foregroundStyle(.secondary)
        }
    }
}

struct ThreadReplyCount: View {
    let count: Int64
    var body: some View {
        if count == 1 { Text("1 reply") } else { Text("\(count) replies") }
    }
}

struct ThreadHeatBadge: View {
    let activity: ThreadActivity
    /// A live list publishes its calibrated clock on transitions. Only static
    /// browse results need their own wake-up, and only while a flame is visible.
    var serverNow: Date?
    @State private var tick = Date()

    var body: some View {
        let now = serverNow ?? max(tick, Date())
        let heat = activity.heat(at: now)
        if heat != .normal {
            let flame = Image(systemName: "flame.fill")
                .foregroundStyle(heat == .hot ? Color.red : .orange)
                .accessibilityLabel(
                    heat == .hot ? Text("Hot discussion") : Text("Popular discussion"))
            if serverNow == nil {
                let next = activity.nextChange(after: now)
                flame.task(id: next) {
                    do {
                        try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
                    } catch { return }
                    tick = Date()
                }
            } else {
                flame
            }
        }
    }
}
