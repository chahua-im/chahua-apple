import ChahuaAPI
import SwiftUI

/// Pin availability determines header geometry; only this child observes the date
/// used to select a pin. Scrolling must not invalidate the screen or its composer.
struct ChatDetailPinnedMessageBar: View {
    let scope: ConversationKey
    let sourceGroupID: String?
    @Environment(\.openUserProfile) private var openUserProfile
    @State private var selectedProfile: UserProfileRoute?
    @ObservedObject var controller: ChatPinController
    @ObservedObject var viewport: TimelineViewportPresentation
    let canManage: () -> Bool
    @Binding var showsPinnedMessages: Bool
    let onJump: (MessageResponse) -> Void
    let onOpenThread: ((MessageResponse) -> Void)?
    let onRequestPinChange: (MessageResponse) -> Void
    @Binding var selectedPin: String?
    let jumpInGroup: (MessageID) async -> TimelineMessageJumpOutcome
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private var popoverPresentation: Binding<Bool> {
        // Thread lists have a stable sheet presenter, including their empty state.
        if scope.threadID != nil { return .constant(false) }
        #if os(iOS)
            if horizontalSizeClass == .compact { return .constant(false) }
        #endif
        return $showsPinnedMessages
    }

    private var pins: [PinResponse] { controller.pinsByScope[scope] ?? [] }

    var body: some View {
        if let pin = pins.first(where: { $0.id == selectedPin })
            ?? ChatPinSelection.activePin(
                in: pins, bottomVisibleMessageDate: viewport.value.bottomVisibleMessageDate)
        {
            ChatPinnedMessageBar(
                pin: pin, count: pins.count,
                position: pins.firstIndex(where: { $0.message.id == pin.message.id }).map {
                    $0 + 1
                },
                onJump: {
                    guard scope.threadID == nil, sourceGroupID != nil,
                        pin.message.replyRootId == nil
                    else {
                        onJump(pin.message)
                        return
                    }
                    Task {
                        guard await jumpInGroup(pin.message.id) == .reached,
                            let index = pins.firstIndex(where: { $0.id == pin.id })
                        else { return }
                        selectedPin = pins[(index + 1) % pins.count].id
                    }
                },
                onShowAll: { showsPinnedMessages = true },
                onOpenThread: scope.threadID == nil && pin.message.threadInfo != nil
                    && onOpenThread != nil ? { onOpenThread?(pin.message) } : nil,
                onUnpin: canManage()
                    && !controller.pendingByScope[scope, default: []].contains(pin.message.id)
                    ? { onRequestPinChange(pin.message) } : nil
            )
            .popover(
                isPresented: popoverPresentation, attachmentAnchor: .rect(.bounds), arrowEdge: .top
            ) {
                ChatPinnedMessagesSheet(
                    scope: scope, controller: controller, canManage: canManage,
                    onSelect: onJump,
                    onProfile: { selectedProfile = .init(uid: $0, groupID: sourceGroupID) },
                    onOpenThread: scope.threadID == nil ? onOpenThread : nil
                )
                .frame(width: 420, height: 420)
            }
            .onChange(of: showsPinnedMessages) { _, presented in
                if !presented, let selectedProfile {
                    self.selectedProfile = nil
                    openUserProfile(selectedProfile)
                }
            }
        } else if sourceGroupID != nil && scope.threadID == nil
            && controller.loadingScopes.contains(scope)
        {
            ProgressView("Loading pinned messages…")
                .frame(maxWidth: .infinity, minHeight: 44)
                .modifier(ChatGlassSurface(shape: RoundedRectangle(cornerRadius: 24)))
        } else if controller.failedScopes.contains(scope) {
            Button {
                Task {
                    await controller.load(
                        chatID: scope.chatID, threadID: scope.threadID, force: true)
                }
            } label: {
                Label("Couldn’t load pinned messages. Retry", systemImage: "arrow.clockwise")
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal, 12)
            }
            .buttonStyle(.plain)
            .modifier(
                ChatGlassSurface(shape: RoundedRectangle(cornerRadius: 24, style: .continuous)))
        }
    }
}
