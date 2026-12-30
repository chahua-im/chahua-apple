import ChahuaAPI
import CryptoKit
import Foundation
import XCTest

@testable import chahua_apple

@MainActor
final class ConversationDisplayPreferencesTests: XCTestCase {
    func testGroupSubtitleUsesReportedMembership() {
        let chat = ChatListItem(id: "7", unreadCount: 0, archived: false, kind: .group)
        var state = ChatPresenceSnapshot()
        XCTAssertNil(ChatPresenceDisplay.subtitle(for: chat, in: state))
        state.groupPresence["7"] = GroupPresenceResponse(
            chatId: "7", memberCount: 1, onlineCount: 0)
        XCTAssertEqual(
            ChatPresenceDisplay.subtitle(for: chat, in: state),
            AppLanguage.localized("1 member · \(0) online"))
        XCTAssertEqual(
            ChatPresenceDisplay.subtitle(for: chat, in: state, language: .simplifiedChinese),
            "1 名成员 · 0 人在线")
        XCTAssertEqual(
            ChatPresenceDisplay.subtitle(for: chat, in: state, language: .traditionalChinese),
            "1 名成員 · 0 人在線上")
        state.groupPresence["7"] = GroupPresenceResponse(
            chatId: "7", memberCount: 2, onlineCount: 1)
        XCTAssertEqual(
            ChatPresenceDisplay.subtitle(for: chat, in: state),
            AppLanguage.localized("\(2) members · \(1) online"))
    }

    func testGroupHeaderOnlineThresholds() {
        let chat = ChatListItem(id: "7", unreadCount: 0, archived: false, kind: .group)
        var state = ChatPresenceSnapshot()
        for (members, minimum) in [(10, 2), (11, 3), (100, 3), (101, 4), (1000, 4), (1001, 5)] {
            state.groupPresence["7"] = .init(
                chatId: "7", memberCount: UInt32(members), onlineCount: UInt32(minimum - 1))
            XCTAssertEqual(
                ChatPresenceDisplay.subtitle(for: chat, in: state, isChatHeader: true),
                AppLanguage.localized("\(members) members"))
            state.groupPresence["7"] = .init(
                chatId: "7", memberCount: UInt32(members), onlineCount: UInt32(minimum))
            XCTAssertEqual(
                ChatPresenceDisplay.subtitle(for: chat, in: state, isChatHeader: true),
                ChatPresenceDisplay.subtitle(for: chat, in: state))
        }
    }

    private func isolatedDefaults() -> UserDefaults {
        let name = "ConversationDisplayPreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testFirstAccountImportsExplicitBooleansAndNeverReimports() {
        let defaults = isolatedDefaults()
        defaults.set(false, forKey: "chat.list.showThreadsInMessages")
        defaults.set(true, forKey: "chat.timeline.showAllAvatars")
        defaults.set(false, forKey: "chat.timeline.showDmDetails")
        let preferences = ConversationDisplayPreferences(defaults: defaults, namespace: "backend")
        preferences.activate(uid: 1)
        let imported = ConversationDisplayValues(
            showThreadsInMessages: false, showAllAvatars: true, showDmDetails: false)
        XCTAssertEqual(preferences.values, imported)
        XCTAssertNil(defaults.object(forKey: "chat.timeline.showAllAvatars"))
        preferences.activate(uid: 2)
        XCTAssertEqual(preferences.values, ConversationDisplayValues())
        preferences.setShowAllAvatars(true, for: 2)
        preferences.activate(uid: 1)
        XCTAssertEqual(preferences.values, imported)
        defaults.set(true, forKey: "chat.list.showThreadsInMessages")
        let reopened = ConversationDisplayPreferences(defaults: defaults, namespace: "backend")
        reopened.activate(uid: 1)
        XCTAssertEqual(reopened.values, imported)
        reopened.activate(uid: 2)
        XCTAssertTrue(reopened.values.showAllAvatars)
        XCTAssertTrue(reopened.values.showThreadsInMessages)
    }

    func testInvalidLegacyValuesRemainAndAbsentFieldsUseBuiltIns() {
        let defaults = isolatedDefaults()
        defaults.set(1, forKey: "chat.list.showThreadsInMessages")
        defaults.set("true", forKey: "chat.timeline.showAllAvatars")
        let preferences = ConversationDisplayPreferences(defaults: defaults, namespace: "backend")
        preferences.activate(uid: 1)
        XCTAssertEqual(preferences.values, ConversationDisplayValues())
        XCTAssertEqual(defaults.object(forKey: "chat.list.showThreadsInMessages") as? Int, 1)
        XCTAssertEqual(defaults.string(forKey: "chat.timeline.showAllAvatars"), "true")
        XCTAssertNotNil(defaults.dictionary(forKey: "chat.display.preferences.v1")?["legacyOwner"])
    }

    func testScopedValuesWinMigrationAndOtherAccountsSurviveWrites() {
        let defaults = isolatedDefaults()
        let hash = SHA256.hash(data: Data("backend".utf8))
            .map { String(format: "%02x", $0) }.joined()
        defaults.set(
            [
                "accounts": [
                    "\(hash).1": ["showAllAvatars": false],
                    "\(hash).2": ["showDmDetails": false],
                ]
            ], forKey: "chat.display.preferences.v1")
        defaults.set(true, forKey: "chat.timeline.showAllAvatars")
        defaults.set(false, forKey: "chat.timeline.showDmDetails")
        let preferences = ConversationDisplayPreferences(defaults: defaults, namespace: "backend")
        preferences.activate(uid: 1)
        XCTAssertFalse(preferences.values.showAllAvatars)
        XCTAssertFalse(preferences.values.showDmDetails)
        preferences.setShowThreadsInMessages(false, for: 1)
        preferences.activate(uid: 2)
        XCTAssertFalse(preferences.values.showDmDetails)
        XCTAssertTrue(preferences.values.showThreadsInMessages)
        let otherBackend = ConversationDisplayPreferences(defaults: defaults, namespace: "other")
        otherBackend.activate(uid: 1)
        XCTAssertEqual(otherBackend.values, ConversationDisplayValues())
        otherBackend.setShowAllAvatars(true, for: 1)
        preferences.activate(uid: 1)
        XCTAssertFalse(preferences.values.showThreadsInMessages)
        XCTAssertFalse(preferences.values.showAllAvatars)
    }

    func testGroupFilterAndWindowPrivacyStayWithTheAccountAndServer() {
        let defaults = isolatedDefaults()
        let preferences = ConversationDisplayPreferences(defaults: defaults, namespace: "a")
        preferences.activate(uid: 12)
        preferences.setHideBlockedGroupMessages(true, for: 12)
        preferences.setPauseFollowingOnBlur(true, for: 12)
        preferences.setShowChatWindowTitle(true, for: 12)
        preferences.installBlockedUsers([42], for: 12)
        preferences.activate(uid: 13)
        preferences.installBlockedUsers([99], for: 12)
        XCTAssertEqual(preferences.values, .init())
        let reopened = ConversationDisplayPreferences(defaults: defaults, namespace: "a")
        reopened.activate(uid: 12)
        XCTAssertTrue(reopened.values.hidesGroupSender(42))
        XCTAssertFalse(reopened.values.hidesGroupSender(99))
        XCTAssertTrue(reopened.values.pauseFollowingOnBlur)
        XCTAssertTrue(reopened.values.showChatWindowTitle)
        let other = ConversationDisplayPreferences(defaults: defaults, namespace: "b")
        other.activate(uid: 12)
        XCTAssertEqual(other.values, .init())
        reopened.reset(uid: 12)
        XCTAssertEqual(reopened.values, .init())
    }

    func testPositionsAreOptInAndRespectAccountAndThreadBoundaries() {
        let defaults = isolatedDefaults()
        let chat = ConversationKey(chatID: "9")
        let thread = ConversationKey(chatID: "9", threadID: "99")
        let first = ConversationDisplayPreferences(defaults: defaults, namespace: "test")
        first.activate(uid: 7)
        first.rememberPosition(MessageID(2), for: chat, uid: 7)
        first.setResumeLastPosition(true, for: 7)
        XCTAssertNil(first.readingPosition(for: chat, uid: 7))
        first.rememberPosition(MessageID(20), for: chat, uid: 7)
        first.rememberPosition(MessageID(105), for: thread, uid: 7)
        let second = ConversationDisplayPreferences(defaults: defaults, namespace: "test")
        second.activate(uid: 8)
        second.setResumeLastPosition(true, for: 8)
        XCTAssertNil(second.readingPosition(for: chat, uid: 8))
        second.rememberPosition(MessageID(22), for: chat, uid: 7)
        second.activate(uid: 7)
        XCTAssertEqual(second.readingPosition(for: chat, uid: 7), MessageID(20))
        XCTAssertEqual(second.readingPosition(for: thread, uid: 7), MessageID(105))
        second.reset(uid: 7)
        second.setResumeLastPosition(true, for: 7)
        XCTAssertNil(second.readingPosition(for: thread, uid: 7))
    }

    func testInactiveAndStaleSettersCannotChangeAccountValues() {
        let defaults = isolatedDefaults()
        let preferences = ConversationDisplayPreferences(defaults: defaults, namespace: "backend")
        preferences.setShowAllAvatars(true, for: 1)
        XCTAssertNil(defaults.dictionary(forKey: "chat.display.preferences.v1"))
        preferences.activate(uid: 1)
        preferences.setShowAllAvatars(true, for: 1)
        preferences.activate(uid: 2)
        preferences.setShowThreadsInMessages(false, for: 1)
        XCTAssertEqual(preferences.values, ConversationDisplayValues())
        preferences.activate(uid: nil)
        preferences.setShowAllAvatars(true, for: 2)
        XCTAssertNil(preferences.activeUID)
        XCTAssertEqual(preferences.values, ConversationDisplayValues())
        preferences.activate(uid: 1)
        XCTAssertTrue(preferences.values.showAllAvatars)
        XCTAssertTrue(preferences.values.showThreadsInMessages)
    }
}
