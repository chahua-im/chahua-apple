import Combine
import Foundation

/// Scroll-driven chrome has its own observation boundary. Updating a visible-message
/// date must not rebuild the conversation's composer, sheets, or interaction hosts.
@MainActor
final class TimelineViewportPresentation: ObservableObject {
    struct Value: Equatable {
        var bottomVisibleMessageDate: Date?
        var showsJumpToLatest = false
        var unreadCount: Int64 = 0
    }

    @Published private(set) var value = Value()
    @Published private(set) var scrolling = false
    private var idleTask: Task<Void, Never>?
    private var lastScroll = ContinuousClock.now

    func noteScroll() {
        lastScroll = .now
        guard !scrolling else { return }
        scrolling = true
        idleTask = Task { [weak self] in
            while let deadline = self?.lastScroll.advanced(by: .milliseconds(300)) {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                if self?.lastScroll.advanced(by: .milliseconds(300)) == deadline { break }
            }
            self?.scrolling = false
        }
    }

    func update(bottomVisibleMessageDate: Date?, showsJumpToLatest: Bool, unreadCount: Int64) {
        let next = Value(
            bottomVisibleMessageDate: bottomVisibleMessageDate,
            showsJumpToLatest: showsJumpToLatest, unreadCount: unreadCount)
        guard next != value else { return }
        value = next
    }
}
