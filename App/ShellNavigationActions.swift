import Foundation

/// Environment closures participate in SwiftUI invalidation even through an
/// Equatable view boundary. Keep their identity stable while refreshing their
/// imperative targets; unrelated list updates must not redraw the open timeline.
@MainActor
final class ShellNavigationActions {
    var profileHandler: ((UserProfileRoute) -> Void)?
    var inviteHandler: ((String) -> Void)?

    lazy var openProfile: (UserProfileRoute) -> Void = { [weak self] route in
        self?.profileHandler?(route)
    }
    lazy var openInvite: (String) -> Void = { [weak self] code in
        self?.inviteHandler?(code)
    }

    func clear() {
        profileHandler = nil
        inviteHandler = nil
    }
}
