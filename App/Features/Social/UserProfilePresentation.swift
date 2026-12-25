import ChahuaAPI
import SwiftUI

#if os(iOS)
    import UIKit
#endif

/// Profiles are independent cards on Mac/iPad, never pages inside a chat inspector.
/// Compact iPhone retains native pushed navigation.
struct UserProfilePresentation: ViewModifier {
    @Binding var route: UserProfileRoute?
    let currentUserID: Int32
    let store: ChatStore
    let onOpenChat: (ChatListItem) -> Void

    static var usesModal: Bool {
        #if os(macOS)
            true
        #else
            UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    func body(content: Content) -> some View {
        if Self.usesModal {
            content.voicePlaybackCovered(route != nil).sheet(
                isPresented: Binding(
                    get: { route != nil }, set: { if !$0 { route = nil } }
                )
            ) {
                if let route {
                    NavigationStack {
                        UserProfileView(
                            uid: route.uid, currentUserID: currentUserID, store: store,
                            onClose: { self.route = nil }, sourceGroupID: route.groupID,
                            onOpenChat: { chat in
                                self.route = nil
                                onOpenChat(chat)
                            }
                        )
                        .voicePlaybackHeader()
                    }
                    .voicePlaybackCover { self.route = nil }
                    .id(route)
                    .modifier(ProfileModalSizing())
                }
            }
        } else {
            content.navigationDestination(item: $route) { route in
                UserProfileView(
                    uid: route.uid, currentUserID: currentUserID, store: store,
                    sourceGroupID: route.groupID, onOpenChat: onOpenChat
                )
                .voicePlaybackHeader()
            }
        }
    }
}

struct ProfileModalSizing: ViewModifier {
    private var idealHeight: CGFloat {
        #if os(macOS)
            480
        #else
            520
        #endif
    }
    func body(content: Content) -> some View {
        if !UserProfilePresentation.usesModal {
            content.frame(minWidth: 320, minHeight: 420)
        } else if #available(iOS 18, macOS 15, *) {
            content
                .frame(
                    minWidth: 320, idealWidth: 380, maxWidth: 460,
                    minHeight: 260, idealHeight: idealHeight, maxHeight: 640
                )
                .presentationSizing(.fitted)
                .presentationCornerRadius(20)
        } else {
            content.frame(minWidth: 320, idealWidth: 380, minHeight: 450)
                .presentationCornerRadius(20)
        }
    }
}
