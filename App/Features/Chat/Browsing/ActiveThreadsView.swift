import ChahuaAPI
import SwiftUI

struct ActiveThreadsView: View {
    let store: ChatStore
    let chat: ChatListItem
    let currentUserID: Int32
    @ObservedObject var discovery: ThreadDiscovery
    @Environment(\.dismiss) private var dismiss
    @State private var order: [MessageID] = []
    @State private var atTop = true
    @State private var selected: ActiveThread?
    @State private var subscription: ThreadSubscriptionModel?

    private var items: [ActiveThread] {
        guard chat.id == discovery.chatID else { return [] }
        if atTop { return discovery.items }
        var remaining = Dictionary(uniqueKeysWithValues: discovery.items.lazy.map { ($0.id, $0) })
        var result = order.compactMap { remaining.removeValue(forKey: $0) }
        if !remaining.isEmpty { result += discovery.items.filter { remaining[$0.id] != nil } }
        return result
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 1)
                        .onGeometryChange(
                            for: Bool.self, of: { $0.frame(in: .named("activeList")).minY >= -1 }
                        ) {
                            atTop = $0
                        }
                    let rows = items
                    let now = discovery.serverNow
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { item in
                            Button {
                                subscription = ThreadSubscriptionModel(
                                    chatID: chat.id, threadID: item.id.description, store: store)
                                selected = item
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    ThreadExcerpt(preview: item.rootPreview, isGroup: true)
                                    HStack {
                                        ThreadHeatBadge(activity: item.activity, serverNow: now)
                                        ThreadReplyCount(count: item.replyCount)
                                        Spacer()
                                        Text(item.activity.lastReplyAt, style: .time)
                                    }.font(.caption).foregroundStyle(.secondary)
                                }.padding().contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Divider()
                        }
                    }
                    .onChange(of: rows.map(\.id), initial: true) { _, ids in
                        if selected == nil && !ids.isEmpty { order = ids }
                    }
                    if rows.isEmpty {
                        if discovery.retrying {
                            ProgressView("Loading threads…").padding()
                        } else if discovery.failed {
                            Button("Couldn’t load threads. Retry") { discovery.reconcileWatch() }
                                .padding()
                        } else {
                            Text("No active threads").foregroundStyle(.secondary).padding()
                        }
                    }
                }
            }
            .coordinateSpace(name: "activeList")
            .navigationTitle("Active Threads")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(item: $selected) { item in
                ChatDetailPresentation(
                    chat: chat, currentUserID: currentUserID, store: store,
                    navigationTitle: AppLanguage.localized("Thread"), threadID: item.id.description
                )
                .toolbar {
                    if let subscription {
                        ToolbarItem(placement: .primaryAction) {
                            ThreadSubscriptionMenu(model: subscription).frame(width: 36, height: 36)
                        }
                    }
                }
            }
        }
        .onAppear { store.setThreadBrowserVisible(true, chatID: chat.id) }
        .onDisappear { store.setThreadBrowserVisible(false, chatID: chat.id) }
        .environment(\.pushSplitDetail, nil)
        .environment(\.chatHeaderInset, 0)
        .voicePlaybackCover { dismiss() }
        .onReceive(store.chatAccessInvalidations) { if $0 == chat.id { dismiss() } }
        #if os(macOS)
            .frame(minWidth: 420, idealWidth: 560, minHeight: 400, idealHeight: 620)
        #endif
    }
}
