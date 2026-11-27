import ChahuaAPI
import Foundation

/// Keep the invitation and idempotency key together, including when dispatch fails or is cancelled.
struct GroupInviteSendAttempt {
    let invite: GroupInvite
    let destination: ChatListItem
    let clientGeneratedID: String

    init(
        invite: GroupInvite, destination: ChatListItem,
        clientGeneratedID: String = UUID().uuidString
    ) {
        self.invite = invite
        self.destination = destination
        self.clientGeneratedID = clientGeneratedID
    }

    var body: SendGroupInviteBody {
        .init(
            sourceChatId: invite.chatId, inviteId: invite.id,
            destinationChatId: destination.id, clientGeneratedId: clientGeneratedID)
    }
}

enum GroupInviteDeliveryError: LocalizedError, Equatable {
    case noDirectChat, blocking, blockedBy, cannotMessage

    static func requireDirectPermission(_ relationship: FriendRelationshipResponse) throws {
        if relationship.blocking == true { throw Self.blocking }
        if relationship.blockedBy == true { throw Self.blockedBy }
        if !relationship.canDm { throw Self.cannotMessage }
    }

    var errorDescription: String? {
        switch self {
        case .noDirectChat:
            AppLanguage.localized("No eligible direct chat exists for this recipient.")
        case .blocking:
            AppLanguage.localized("Unblock this user before sending an invitation card.")
        case .blockedBy: AppLanguage.localized("This user does not allow you to send messages.")
        case .cannotMessage: AppLanguage.localized("You cannot send messages to this user.")
        }
    }
}
