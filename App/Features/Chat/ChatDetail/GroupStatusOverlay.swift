import ChahuaAPI
import SwiftUI

/// Edits and recency changes do not restart a turn. New arrivals join the end
/// of this round. Only the next round uses the updated recency order.
struct DiscussionRound: Equatable {
    private(set) var ids: [MessageID] = []
    private var latest: [MessageID] = []
    private(set) var index = 0
    var current: MessageID? { ids.indices.contains(index) ? ids[index] : nil }

    mutating func reconcile(_ latest: [MessageID]) {
        self.latest = latest
        var pending = Set(latest)
        index = ids.prefix(index).reduce(0) { $0 + (pending.contains($1) ? 1 : 0) }
        ids.removeAll { pending.remove($0) == nil }
        ids.append(contentsOf: latest.filter { pending.contains($0) })
        if index >= ids.count {
            ids = latest
            index = 0
        }
    }

    mutating func advance(_ step: Int) {
        guard ids.count > 1 else { return }
        let last = current
        index += step
        if index < 0 { index = ids.count - 1 }
        if index >= ids.count {
            ids = latest
            if ids.count > 1, ids.first == last {
                let first = ids.removeFirst()
                ids.append(first)
            }
            index = 0
        }
    }
}

/// The existing secondary header measures these bars together, including when
/// playback temporarily takes precedence. Updates do not rebuild the composer.
struct GroupStatusOverlay<Pins: View, Playback: View>: ViewModifier {
    @ObservedObject var discovery: ThreadDiscovery
    let viewport: TimelineViewportPresentation
    let groupID: String?
    let preferenceKey: String
    let pins: [PinResponse]
    let hasPins: Bool
    let needsPlayback: Bool
    let playbackEligible: Bool
    let paused: Bool
    let openThread: (MessageID) -> Void
    let showList: () -> Void
    @ViewBuilder let pinBar: (Binding<String?>) -> Pins
    @ViewBuilder let playback: () -> Playback

    func body(content: Content) -> some View {
        let watched = groupID != nil && groupID == discovery.chatID
        let hasActivity = watched && (!discovery.items.isEmpty || discovery.failed)
        let eligible = hasPins || hasActivity
        let kind = ChatSecondaryHeaderKind.select(needsPlayback: needsPlayback, hasPins: eligible)
        content.modifier(
            ChatSecondaryHeaderOverlay(
                kind: kind, pinsEligible: eligible, playbackEligible: playbackEligible,
                pins: { status(watched: watched, visible: kind == .pins) },
                playback: playback))
    }

    @ViewBuilder
    private func status(watched: Bool, visible: Bool) -> some View {
        if groupID != nil {
            let retry: (() -> Void)? =
                watched && discovery.failed
                ? { discovery.reconcileWatch() } : nil
            GroupStatusBars<Pins>(
                key: preferenceKey, pins: pins, hasPins: hasPins,
                items: watched ? discovery.items : [], serverNow: discovery.serverNow,
                paused: paused || !visible, viewport: viewport,
                retry: retry, retrying: watched && discovery.retrying,
                openThread: openThread, showList: showList, pinBar: pinBar)
        } else {
            pinBar(.constant(nil))
        }
    }
}

private struct GroupStatusBars<Pins: View>: View {
    let pins: [PinResponse]
    let hasPins: Bool
    let items: [ActiveThread]
    let serverNow: Date
    let paused: Bool
    @ObservedObject var viewport: TimelineViewportPresentation
    let retry: (() -> Void)?
    let retrying: Bool
    @GestureState private var pressing = false
    let openThread: (MessageID) -> Void
    let showList: () -> Void
    let pinBar: (Binding<String?>) -> Pins
    @AppStorage private var foldedThreads: Bool
    @AppStorage private var foldedPins: Bool
    @AppStorage private var foldedThrough: Double
    @State private var selectedPin: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        key: String, pins: [PinResponse], hasPins: Bool, items: [ActiveThread], serverNow: Date,
        paused: Bool, viewport: TimelineViewportPresentation, retry: (() -> Void)?,
        retrying: Bool,
        openThread: @escaping (MessageID) -> Void, showList: @escaping () -> Void,
        pinBar: @escaping (Binding<String?>) -> Pins
    ) {
        self.pins = pins
        self.hasPins = hasPins
        self.items = items
        self.serverNow = serverNow
        self.paused = paused
        self.viewport = viewport
        self.retry = retry
        self.retrying = retrying
        self.openThread = openThread
        self.showList = showList
        self.pinBar = pinBar
        _foldedThreads = .init(wrappedValue: false, key + ".threads")
        _foldedPins = .init(wrappedValue: false, key + ".pins")
        _foldedThrough = .init(wrappedValue: 0, key + ".pinnedAt")
    }

    var body: some View {
        let latest = pins.max { $0.pinnedAt < $1.pinnedAt }
        let hasThreads = !items.isEmpty || retry != nil
        let idle = !viewport.scrolling && !paused && !pressing
        VStack(alignment: .trailing, spacing: 6) {
            if hasPins && !foldedPins {
                HStack(spacing: 6) {
                    pinBar($selectedPin)
                    collapse("Collapse pinned messages") {
                        if let latest {
                            foldedThrough = max(
                                foldedThrough, latest.pinnedAt.timeIntervalSince1970)
                        } else if foldedThrough == 0 {
                            foldedThrough = -1
                        }
                        foldedPins = true
                    }
                }
            }
            if hasThreads && !foldedThreads {
                HStack(spacing: 6) {
                    if !items.isEmpty {
                        DiscussionCarousel(
                            items: items, serverNow: serverNow,
                            paused: !idle, openThread: openThread, showList: showList)
                    } else if retrying {
                        ProgressView("Loading threads…").frame(maxWidth: .infinity, minHeight: 44)
                    } else if let retry {
                        Button("Couldn’t load threads. Retry", action: retry).buttonStyle(.bordered)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    collapse("Collapse active threads") { foldedThreads = true }
                }
            }
            if (foldedPins && hasPins) || (foldedThreads && hasThreads) {
                HStack(spacing: 6) {
                    if foldedPins && hasPins {
                        expand("Pinned", icon: "pin", count: pins.count) { foldedPins = false }
                    }
                    if foldedThreads && hasThreads {
                        let heated = items.contains { $0.activity.heat(at: serverNow) != .normal }
                        expand(
                            "Active Threads", icon: "bubble.left.and.bubble.right",
                            count: items.count
                        ) {
                            foldedThreads = false
                        }
                        .phaseAnimator(
                            heated && !reduceMotion && !paused ? [false, true] : [false]
                        ) { content, emphasized in
                            content.foregroundStyle(
                                heated && (reduceMotion || emphasized)
                                    ? Color.orange : Color.accentColor)
                        } animation: { _ in
                            .easeInOut(duration: 1.8)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0).updating($pressing) { _, held, _ in held = true }
        )
        .onChange(of: idle ? latest?.pinnedAt : nil, initial: true) { _, date in
            guard foldedPins, let date else { return }
            if foldedThrough < 0 {
                // Folding while the first load failed should not treat the
                // existing pins returned by Retry as a new announcement.
                foldedThrough = date.timeIntervalSince1970
            } else if date.timeIntervalSince1970 > foldedThrough {
                selectedPin = latest?.id
                foldedPins = false
            }
        }
        .onChange(of: viewport.scrolling) { _, scrolling in if scrolling { selectedPin = nil } }
    }

    private func collapse(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.up").frame(width: 36, height: 36)
                .modifier(ChatGlassSurface(shape: Circle())).contentShape(Circle())
        }.buttonStyle(.plain).accessibilityLabel(title)
    }

    private func expand(
        _ title: LocalizedStringKey, icon: String, count: Int, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            RoundChipLayout(isCircular: false) {
                Label {
                    countLabel(count)
                } icon: {
                    Image(systemName: icon)
                }
                .font(.subheadline.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 9)
            }
            .modifier(ChatGlassSurface(shape: Capsule())).contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(countLabel(count))
    }

    private func countLabel(_ count: Int) -> Text {
        count == 0 ? Text(verbatim: "?") : Text(count, format: .number)
    }
}

private struct DiscussionCarousel: View {
    let items: [ActiveThread]
    let serverNow: Date
    let paused: Bool
    let openThread: (MessageID) -> Void
    let showList: () -> Void
    @State private var round = DiscussionRound()
    @State private var hover = false

    var body: some View {
        let ids = items.map(\.id)
        let current = items.first { $0.id == round.current } ?? items.first!
        let playing = !paused && !hover && items.count > 1
        HStack(spacing: 6) {
            Button {
                openThread(current.id)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Active Threads").fontWeight(.semibold).foregroundStyle(
                            Color.accentColor)
                        ThreadHeatBadge(activity: current.activity, serverNow: serverNow)
                        ThreadReplyCount(count: current.replyCount).foregroundStyle(.secondary)
                    }.font(.caption).lineLimit(1)
                    ThreadExcerpt(preview: current.rootPreview, isGroup: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            // If the displayed root expires during a press, discard the old
            // control instead of opening the item that took its place.
            .id(current.id)
            .highPriorityGesture(
                DragGesture(minimumDistance: 32)
                    .onEnded { value in
                        if abs(value.translation.width) > 32 {
                            round.advance(value.translation.width < 0 ? 1 : -1)
                        }
                    })
            Button(action: showList) {
                HStack(spacing: 4) {
                    Text(verbatim: "\(round.index + 1)/\(items.count)").font(
                        .caption.monospacedDigit())
                    Image(systemName: "list.dash")
                }.fixedSize().frame(minHeight: 40).contentShape(Rectangle())
            }.accessibilityLabel("Active Threads")
        }
        .buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 6)
        .modifier(ChatGlassSurface(shape: RoundedRectangle(cornerRadius: 22)))
        .onHover { hover = $0 }
        .onChange(of: ids, initial: true) { _, latest in round.reconcile(latest) }
        .task(id: playing ? current.id : nil) {
            guard playing else { return }
            let heat = current.activity.heat(at: serverNow)
            do { try await Task.sleep(for: .seconds(6 + heat.rawValue)) } catch { return }
            round.advance(1)
        }
    }
}
