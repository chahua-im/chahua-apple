import SwiftUI

struct ConversationScopePicker: View {
    #if os(macOS)
        @ScaledMetric(relativeTo: .subheadline) private var titleSize = 12.0
        private let badgeSize: CGFloat = 9
    #else
        @ScaledMetric(relativeTo: .subheadline) private var titleSize = 15.0
        private let badgeSize: CGFloat = 10
    #endif

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var trackSpace
    @State private var tabFrames: [ConversationListScope: CGRect] = [:]
    @GestureState private var dragX: CGFloat?

    @Binding var selection: ConversationListScope
    var badges = ConversationTabBadges()
    var badgeColor = ConversationListPreferences.defaultUnreadBadgeColor
    var archivedBadges: ConversationTabBadges? = nil
    var archiveProgress: CGFloat = 0

    var body: some View {
        let track = ConversationScopeDragTrack(frames: tabFrames)
        ScopeTabLayout {
            ForEach(ConversationListScope.allCases) { scope in
                tab(scope)
                    .onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named(trackSpace))
                    } action: { frame in
                        tabFrames[scope] = frame
                    }
            }
        }
        .padding(.horizontal, 3)
        .frame(minWidth: 0, maxWidth: .infinity)
        .modifier(ChatGlassSurface(shape: Capsule(style: .circular)))
        .simultaneousGesture(selectionDrag(in: track))
        .overlay(alignment: .topLeading) {
            if let dragX, let frame = track.lensFrame(at: dragX) {
                dragLens
                    .frame(width: frame.width + 8, height: frame.height + 6)
                    .position(x: frame.midX, y: frame.midY)
                    .transition(.opacity)
            }
        }
        .coordinateSpace(.named(trackSpace))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: dragX != nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation scope")
    }

    private func selectionDrag(in track: ConversationScopeDragTrack) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(trackSpace))
            .updating($dragX) { value, x, transaction in
                transaction.animation = nil
                x = track.dragX(from: value.startLocation, to: value.location)
            }
            .onEnded { value in
                guard let x = track.dragX(from: value.startLocation, to: value.location),
                    let destination = track.destination(at: x), destination != selection
                else { return }
                selection = destination
            }
    }

    private var dragLens: some View {
        let shape = Capsule(style: .circular)
        return Group {
            if #available(iOS 26, macOS 26, *) {
                // Put clear glass above the labels so it refracts them as it passes.
                Color.clear.glassEffect(.clear, in: shape)
            } else {
                shape.fill(Color.primary.opacity(0.05))
                    .overlay { shape.strokeBorder(Color.primary.opacity(0.15)) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func tab(_ scope: ConversationListScope) -> some View {
        let isSelected = selection == scope
        return Button {
            selection = scope
        } label: {
            Text(scope.localizedTitle)
                .font(.system(size: titleSize, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(isSelected ? 1 : 0.76))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, 2)
                .padding(.top, 4)
                .padding(.vertical, 8)
                .frame(
                    minWidth: 0, maxWidth: .infinity,
                    minHeight: CircularHeaderIcon.diameter, maxHeight: .infinity
                )
                .background {
                    if isSelected && dragX == nil {
                        Capsule(style: .circular)
                            .fill(Color.primary.opacity(0.05))
                            .padding(.vertical, 3)
                    }
                }
                // A badge takes space inside its own tab, never in the title layout.
                .overlay(alignment: .topTrailing) {
                    ZStack(alignment: .trailing) {
                        badge(badges, for: scope)
                            .opacity(archivedBadges == nil ? 1 : 1 - archiveProgress)
                        if let archivedBadges {
                            badge(archivedBadges, for: scope).opacity(archiveProgress)
                        }
                    }
                    .padding(.top, 4)
                    .padding(.trailing, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(scope.localizedTitle))
        .accessibilityValue(
            Text(
                (archiveProgress >= 0.5 ? archivedBadges ?? badges : badges)
                    .accessibilityValue(for: scope))
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func badge(_ values: ConversationTabBadges, for scope: ConversationListScope)
        -> some View
    {
        if let label = values.label(for: scope) {
            RoundChipLayout(isCircular: label.count == 1) {
                Text(label)
                    .font(.system(size: badgeSize, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
            }
            .background(
                values.archived ? Color.gray : badgeColor.color, in: Capsule(style: .circular))
        }
    }
}

/// The rendered frames are the source of truth for both dragging and releasing,
/// including when the labels have unequal widths or the reading order is reversed.
struct ConversationScopeDragTrack {
    let frames: [ConversationListScope: CGRect]

    func dragX(from start: CGPoint, to end: CGPoint) -> CGFloat? {
        guard abs(end.x - start.x) > abs(end.y - start.y),
            let origin = frames.values.first(where: { $0.contains(start) }),
            (origin.minY - 12...origin.maxY + 12).contains(end.y)
        else { return nil }
        return end.x
    }

    func destination(at x: CGFloat) -> ConversationListScope? {
        if let segment = frames.first(where: { x >= $0.value.minX && x < $0.value.maxX }) {
            return segment.key
        }
        return frames.min { abs($0.value.midX - x) < abs($1.value.midX - x) }?.key
    }

    func lensFrame(at x: CGFloat) -> CGRect? {
        var leading: CGRect?
        var trailing: CGRect?
        for frame in frames.values {
            if frame.midX <= x {
                if frame.midX > (leading?.midX ?? -.infinity) { leading = frame }
            } else if frame.midX < (trailing?.midX ?? .infinity) {
                trailing = frame
            }
        }
        guard let leading, let trailing else { return leading ?? trailing }
        let progress = (x - leading.midX) / (trailing.midX - leading.midX)
        let width = leading.width + (trailing.width - leading.width) * progress
        return CGRect(x: x - width / 2, y: leading.minY, width: width, height: leading.height)
    }
}

/// Share extra space by title width without squeezing short tabs below badge width.
private struct ScopeTabLayout: Layout {
    private let minimumWidth: CGFloat = 36

    struct Cache {
        var widths: [CGFloat]
        var totalWidth: CGFloat
        var height: CGFloat
    }

    func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache(widths: [], totalWidth: 0, height: 0)
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let width = max(minimumWidth, size.width)
            cache.widths.append(width)
            cache.totalWidth += width
            cache.height = max(cache.height, size.height)
        }
        return cache
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize
    {
        CGSize(
            width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? cache.totalWidth,
            height: cache.height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
    ) {
        guard cache.totalWidth > 0 else { return }
        let count = CGFloat(subviews.count)
        let base = min(minimumWidth, bounds.width / count)
        let flex = cache.totalWidth - minimumWidth * count
        let availableFlex = max(0, bounds.width - minimumWidth * count)
        let scale = flex > availableFlex ? availableFlex / flex : 1
        let extra = max(0, bounds.width - cache.totalWidth) / count
        var x = bounds.minX
        for (subview, idealWidth) in zip(subviews, cache.widths) {
            let width = base + (idealWidth - minimumWidth) * scale + extra
            subview.place(
                at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

extension ConversationListScope {
    var localizedTitle: LocalizedStringKey {
        switch self {
        case .messages: "All"
        case .groups: "Groups"
        case .dms: "DMs"
        case .threads: "Threads"
        }
    }
}
