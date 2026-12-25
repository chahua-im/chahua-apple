import SwiftUI

/// Only the source of a profile action may supply group context. A selected
/// conversation behind an unrelated profile never grants member controls.
struct UserProfileRoute: Hashable {
    let uid: Int32
    var groupID: String? = nil
}

private struct OpenUserProfileKey: EnvironmentKey {
    static let defaultValue: (UserProfileRoute) -> Void = { _ in }
}

private struct OpenGroupInviteKey: EnvironmentKey {
    static let defaultValue: (String) -> Void = { _ in }
}

extension EnvironmentValues {
    /// The authenticated shell presents profiles without replacing the active draft/timeline.
    var openUserProfile: (UserProfileRoute) -> Void {
        get { self[OpenUserProfileKey.self] }
        set { self[OpenUserProfileKey.self] = newValue }
    }

    var openGroupInvite: (String) -> Void {
        get { self[OpenGroupInviteKey.self] }
        set { self[OpenGroupInviteKey.self] = newValue }
    }
}
