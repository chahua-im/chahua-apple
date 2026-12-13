import ChahuaAPI
import Foundation

enum TimelineScrollIntent: Equatable {
    case bottom(animated: Bool)
    case reveal(TimelineRowID, animated: Bool, highlight: Bool)
    /// Centers the reaction region, falling back to the row when it has no reactions.
    case reaction(TimelineRowID, animated: Bool, highlight: Bool)
    /// Places the last-read row immediately above the unobscured viewport's bottom.
    case readBoundary(TimelineRowID, animated: Bool)
}

struct TimelineScrollRequest: Equatable {
    let id: Int
    let intent: TimelineScrollIntent
}

struct TimelineHostSnapshot {
    let revision: Int
    let windowRevision: Int
    let rows: [TimelineRow]
    let animateFollowing: Bool
    let pendingScroll: TimelineScrollRequest?
}

enum TimelineViewportChangeReason {
    case user
    case layout
    case programmatic
}

struct TimelineViewport: Equatable {
    var firstVisibleIndex: Int?
    var lastVisibleIndex: Int?
    var distanceToTop: CGFloat
    var distanceToBottom: CGFloat
    var height: CGFloat
    /// Confirmed rows intersecting the unobscured viewport, in timeline order.
    /// Partial/tall rows count; rows wholly behind floating chrome do not.
    var visibleMessageIDs: [MessageID] = []
    /// Confirmed bubbles with their bottom edge in the unobscured viewport, in timeline order.
    var visibleMessageEndIDs: [MessageID] = []
    /// Native window focus and visibility at the time of the measurement.
    var allowsReadTracking = true
    /// Confirmed messages whose prepared reaction region has positive-area overlap
    /// with the unobscured viewport. Message-body visibility alone does not count.
    var visibleReactionMessageIDs: [MessageID] = []
    /// Native position before clamping at either edge, including overscroll.
    var scrollOffsetY: CGFloat?
    /// Movement measured in a native scroll callback, before any layout compensation.
    /// Nil when the host cannot measure it directly.
    var userScrollDelta: CGFloat?

    static let empty = TimelineViewport(
        firstVisibleIndex: nil,
        lastVisibleIndex: nil,
        distanceToTop: 0,
        distanceToBottom: 0,
        height: 0
    )

    func isValid(forRowCount count: Int) -> Bool {
        guard height > 0 else { return false }
        if count == 0 { return firstVisibleIndex == nil && lastVisibleIndex == nil }
        guard let firstVisibleIndex, let lastVisibleIndex else { return false }
        return firstVisibleIndex >= 0 && firstVisibleIndex <= lastVisibleIndex
            && lastVisibleIndex < count
    }
}
