import Combine
import SwiftUI

/// Shell-owned memory outlives a pushed archive list, without sharing accounts/windows.
@MainActor
final class ConversationListPresentation: ObservableObject {
    enum Request {
        case reset
    }

    let requests = PassthroughSubject<Request, Never>()
    private(set) var resetGeneration = 0
    fileprivate var offsets: [String: CGFloat] = [:]

    func reset() {
        offsets.removeAll()
        resetGeneration += 1
        requests.send(.reset)
    }
}

/// List has no scroll-offset or pull-distance API on iOS 17 / macOS 14. The native
/// marker observes only its enclosing List, without replacing either scroll delegate.
@MainActor
final class ConversationListScrollScope: ObservableObject {
    #if os(iOS)
        @Published var hasScrolledBehindHeader = false
        // Only the indicator observes drag updates, not the conversation rows.
        let pull = ConversationListPull()
    #endif
    static let refreshDistance: CGFloat = 120
    var onRefresh: (() -> Void)?
    var isRefreshing = false
    var presentation: ConversationListPresentation?
    private var positions: [String: CGFloat] = [:]
    private var context: String?
    private var presentationGeneration = 0
    private var resumeOffset: CGFloat?
    private var isActive = true
    private var maximumPull: CGFloat = 0
    private var isGestureActive = false
    private var pendingOffset: CGFloat?
    private var nativeLifetimeGeneration = 0
    private(set) var driver: (any ConversationListScrollDriver)?

    func select(
        scope: ConversationListScope, archived: Bool, currentUserID: Int32
    ) {
        if let presentation, presentationGeneration != presentation.resetGeneration {
            reset()
        }
        let next = "\(currentUserID):\(scope.rawValue):\(archived)"
        guard context != next else { return }
        savePosition()
        context = next
        let offset = presentation?.offsets[next] ?? positions[next] ?? 0
        resumeOffset = nil
        isGestureActive = false
        maximumPull = 0
        restore(offset)
    }

    func attach(_ driver: any ConversationListScrollDriver, preservingOffset: Bool = false) {
        guard self.driver !== driver else {
            // A replacement viewport host can adopt the same native scroll view.
            // Its ownership invalidates an earlier host's deferred release.
            nativeLifetimeGeneration += 1
            return
        }
        guard isActive else {
            driver.detach()
            return
        }
        if preservingOffset {
            detachDriver()
        } else {
            self.driver?.detach()
        }
        nativeLifetimeGeneration += 1
        self.driver = driver
        if let resumeOffset {
            self.resumeOffset = nil
            driver.restore(offset: resumeOffset)
        } else if let pendingOffset {
            self.pendingOffset = nil
            driver.restore(offset: pendingOffset)
        } else if let context, let offset = positions[context] {
            driver.restore(offset: offset)
        }
    }

    func activate() {
        nativeLifetimeGeneration += 1
        isActive = true
    }

    /// Native marker teardown runs inside SwiftUI's update transaction. Keep its
    /// publication on the next main turn, unless a new marker has taken ownership.
    func detachAfterViewUpdate() {
        let generation = nativeLifetimeGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, nativeLifetimeGeneration == generation else { return }
            detach()
        }
    }

    /// A macOS viewport can remount while the SwiftUI screen stays active. An old
    /// bridge must not detach its replacement or deactivate the still-visible scope.
    func releaseNativeDriverAfterViewUpdate(_ expectedDriver: any ConversationListScrollDriver) {
        let generation = nativeLifetimeGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, nativeLifetimeGeneration == generation, driver === expectedDriver
            else { return }
            detachDriver()
        }
    }

    func reset() {
        positions.removeAll()
        context = nil
        resumeOffset = nil
        pendingOffset = nil
        isGestureActive = false
        maximumPull = 0
        presentationGeneration = presentation?.resetGeneration ?? 0
        restore(0)
    }

    func detach() {
        isActive = false
        detachDriver()
    }

    private func detachDriver() {
        nativeLifetimeGeneration += 1
        guard let driver else { return }
        savePosition()
        resumeOffset = driver.restorationOffset
        driver.detach()
        self.driver = nil
        isGestureActive = false
        maximumPull = 0
    }

    func beginGesture() {
        guard !isGestureActive, !isRefreshing else { return }
        isGestureActive = true
        maximumPull = 0
    }

    func didScroll(offset: CGFloat) {
        if isGestureActive { maximumPull = max(maximumPull, -offset) }
    }

    func endGesture(cancelled: Bool = false) {
        guard isGestureActive else { return }
        isGestureActive = false
        if !cancelled, maximumPull >= Self.refreshDistance, !isRefreshing {
            onRefresh?()
        }
        maximumPull = 0
    }

    private func savePosition() {
        guard let context, let driver else { return }
        positions[context] = max(0, driver.restorationOffset)
        presentation?.offsets[context] = positions[context]
    }

    private func restore(_ offset: CGFloat) {
        if let driver {
            driver.restore(offset: offset)
        } else {
            pendingOffset = offset
        }
    }

}

@MainActor
protocol ConversationListScrollDriver: AnyObject {
    var offset: CGFloat { get }
    /// The logical target to preserve when replacing a native viewport. A queued
    /// restore can belong to a newly selected scope while `offset` is still stale.
    var restorationOffset: CGFloat { get }
    func restore(offset: CGFloat)
    func detach()
}

extension ConversationListScrollDriver {
    var restorationOffset: CGFloat { offset }
}
