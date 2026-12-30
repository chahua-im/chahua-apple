import ChahuaAPI
import Foundation
import SwiftUI

/// Absolute server snapshots are the only source of status; missing presence stays unknown.
enum ChatPresenceDisplay {
    static func scope(for chat: ChatListItem?) -> PresenceScope {
        guard let chat else { return PresenceScope() }
        switch chat.kind {
        case .dm:
            return PresenceScope(userIDs: chat.peer.map { [$0.uid] } ?? [])
        case .group:
            return PresenceScope(chatIDs: [chat.id])
        }
    }

    static func isOnline(_ chat: ChatListItem, in state: ChatPresenceSnapshot) -> Bool {
        guard chat.kind == .dm, let uid = chat.peer?.uid else { return false }
        return state.userPresence[uid]?.online == true
    }

    static func subtitle(
        for chat: ChatListItem?, in state: ChatPresenceSnapshot, now: Date = Date(),
        isChatHeader: Bool = false, language: AppLanguage = .selected
    )
        -> String?
    {
        guard let chat else { return nil }
        switch chat.kind {
        case .dm:
            guard let uid = chat.peer?.uid, let presence = state.userPresence[uid] else {
                return nil
            }
            return UserPresenceDisplay.subtitle(presence, now: now)
        case .group:
            guard let presence = state.groupPresence[chat.id] else { return nil }
            if isChatHeader {
                let minimum: UInt32 =
                    switch presence.memberCount {
                    case ...10: 2
                    case ...100: 3
                    case ...1000: 4
                    default: 5
                    }
                if presence.onlineCount < minimum {
                    return presence.memberCount == 1
                        ? AppLanguage.localized("1 member", language: language)
                        : AppLanguage.localized(
                            "\(Int(presence.memberCount)) members", language: language)
                }
            }
            if presence.memberCount == 1 {
                return AppLanguage.localized(
                    "1 member · \(Int(presence.onlineCount)) online", language: language)
            }
            return AppLanguage.localized(
                "\(Int(presence.memberCount)) members · \(Int(presence.onlineCount)) online",
                language: language)
        }
    }

}

struct ChatPresenceContent<Content: View>: View {
    @ObservedObject var presence: ChatPresenceStore
    @ViewBuilder let content: (ChatPresenceSnapshot) -> Content

    var body: some View { content(presence.snapshot) }
}

private struct PresenceScopeModifier: ViewModifier {
    let scope: PresenceScope
    let store: ChatStore
    @State private var id = UUID()
    @State private var isMounted = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                isMounted = true
                store.setPresenceScope(scope, for: id)
            }
            .onChange(of: scope) { _, scope in
                guard isMounted else { return }
                store.setPresenceScope(scope, for: id)
            }
            .onDisappear {
                isMounted = false
                store.removePresenceScope(for: id)
            }
    }
}

extension View {
    /// Each mounted consumer owns a stable scope; the store deduplicates and caps the union.
    func presenceScope(_ scope: PresenceScope, store: ChatStore) -> some View {
        modifier(PresenceScopeModifier(scope: scope, store: store))
    }
}
