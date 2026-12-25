import ChahuaAPI
import Combine
import CoreFoundation
import CryptoKit
import Foundation
import SwiftUI

struct ConversationDisplayValues: Equatable {
    var showThreadsInMessages = ConversationListPreferences.defaultShowThreadsInMessages
    var showAllAvatars = ConversationTimelinePreferences.defaultShowAllAvatars
    var showDmDetails = ConversationTimelinePreferences.defaultShowDmDetails
    var resumeLastPosition = false
    var showChatWindowTitle = false
    var pauseFollowingOnBlur = false
    var hideBlockedGroupMessages = false
    // Unknown until the first list arrives. Never flash a blocked thread title on cold start.
    var blockedGroupUsers: Set<Int32>?

    func hidesGroupSender(_ uid: Int32) -> Bool {
        hideBlockedGroupMessages && (blockedGroupUsers?.contains(uid) ?? true)
    }

    func hidesGroupPreview(_ preview: MessagePreview) -> Bool {
        !preview.isDeleted && preview.messageType != .system && hidesGroupSender(preview.sender.uid)
    }

    func hidesGroupMessage(_ message: MessageResponse) -> Bool {
        !message.isDeleted && message.messageType != .system && hidesGroupSender(message.sender.uid)
    }
}

@MainActor
final class ConversationDisplayPreferences: ObservableObject {
    @Published private(set) var values = ConversationDisplayValues()
    private(set) var activeUID: Int32?
    private let defaults: UserDefaults
    private let namespaceHash: String
    private static let storageKey = "chat.display.preferences.v1"
    private static let legacyKeys = [
        "showThreadsInMessages": "chat.list.showThreadsInMessages",
        "showAllAvatars": "chat.timeline.showAllAvatars",
        "showDmDetails": "chat.timeline.showDmDetails",
    ]

    init(defaults: UserDefaults = .standard, namespace: String) {
        self.defaults = defaults
        namespaceHash = SHA256.hash(data: Data(namespace.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    func activate(uid: Int32?) {
        activeUID = uid
        guard let uid else {
            values = ConversationDisplayValues()
            return
        }
        let id = accountID(uid)
        var root = defaults.dictionary(forKey: Self.storageKey) ?? [:]
        var accounts = root["accounts"] as? [String: [String: Any]] ?? [:]
        var account = accounts[id] ?? [:]
        if root["legacyOwner"] == nil {
            var captured: [String: Bool] = [:]
            for (field, key) in Self.legacyKeys {
                if let value = Self.boolean(defaults.object(forKey: key)) {
                    captured[key] = value
                    if Self.boolean(account[field]) == nil { account[field] = value }
                }
            }
            let migrated = Self.decode(account)
            accounts[id] = Self.encode(migrated)
            root["accounts"] = accounts
            root["legacyOwner"] = id
            // Persist ownership before cleanup. UserDefaults is not transactional;
            // the owner prevents a later launch/account from importing again.
            defaults.set(root, forKey: Self.storageKey)
            for (key, value) in captured where Self.boolean(defaults.object(forKey: key)) == value {
                defaults.removeObject(forKey: key)
            }
            values = migrated
        } else {
            values = Self.decode(account)
        }
    }

    func reset(uid: Int32) {
        defaults.removeObject(forKey: "chat.positions.\(accountID(uid))")
        guard var root = defaults.dictionary(forKey: Self.storageKey),
            var accounts = root["accounts"] as? [String: [String: Any]],
            accounts.removeValue(forKey: accountID(uid)) != nil
        else { return }
        root["accounts"] = accounts
        defaults.set(root, forKey: Self.storageKey)
        if activeUID == uid { values = ConversationDisplayValues() }
    }

    func setShowThreadsInMessages(_ value: Bool, for uid: Int32) {
        set(value, key: "showThreadsInMessages", path: \.showThreadsInMessages, uid: uid)
    }

    func setShowAllAvatars(_ value: Bool, for uid: Int32) {
        set(value, key: "showAllAvatars", path: \.showAllAvatars, uid: uid)
    }

    func setResumeLastPosition(_ value: Bool, for uid: Int32) {
        set(value, key: "resumeLastPosition", path: \.resumeLastPosition, uid: uid)
    }

    private func positionKey(_ key: ConversationKey) -> String {
        "\(key.chatID)/\(key.threadID ?? "")"
    }

    func readingPosition(for key: ConversationKey, uid: Int32) -> MessageID? {
        guard activeUID == uid, values.resumeLastPosition,
            let positions = defaults.stringArray(forKey: "chat.positions.\(accountID(uid))")
        else { return nil }
        let prefix = positionKey(key) + ":"
        guard let value = positions.first(where: { $0.hasPrefix(prefix) }) else { return nil }
        return MessageID(String(value.dropFirst(prefix.count)))
    }

    func rememberPosition(_ id: MessageID, for key: ConversationKey, uid: Int32) {
        guard activeUID == uid, values.resumeLastPosition else { return }
        let storage = "chat.positions.\(accountID(uid))"
        var positions = defaults.stringArray(forKey: storage) ?? []
        let prefix = positionKey(key) + ":"
        let value = prefix + id.description
        guard positions.first != value else { return }
        positions.removeAll { $0.hasPrefix(prefix) }
        if positions.count >= 256 { positions.removeLast() }
        positions.insert(value, at: 0)
        defaults.set(positions, forKey: storage)
    }

    func setShowChatWindowTitle(_ value: Bool, for uid: Int32) {
        set(value, key: "showChatWindowTitle", path: \.showChatWindowTitle, uid: uid)
    }

    func setPauseFollowingOnBlur(_ value: Bool, for uid: Int32) {
        set(value, key: "pauseFollowingOnBlur", path: \.pauseFollowingOnBlur, uid: uid)
    }

    func setHideBlockedGroupMessages(_ value: Bool, for uid: Int32) {
        set(value, key: "hideBlockedGroupMessages", path: \.hideBlockedGroupMessages, uid: uid)
    }

    func installBlockedUsers(_ ids: Set<Int32>, for uid: Int32) {
        guard activeUID == uid, values.blockedGroupUsers != ids else { return }
        var root = defaults.dictionary(forKey: Self.storageKey) ?? [:]
        var accounts = root["accounts"] as? [String: [String: Any]] ?? [:]
        accounts[accountID(uid), default: [:]]["blockedGroupUsers"] = Array(ids)
        root["accounts"] = accounts
        defaults.set(root, forKey: Self.storageKey)
        values.blockedGroupUsers = ids
    }

    func setShowDmDetails(_ value: Bool, for uid: Int32) {
        set(value, key: "showDmDetails", path: \.showDmDetails, uid: uid)
    }

    private func set(
        _ value: Bool, key: String, path: WritableKeyPath<ConversationDisplayValues, Bool>,
        uid: Int32
    ) {
        guard activeUID == uid, values[keyPath: path] != value else { return }
        var root = defaults.dictionary(forKey: Self.storageKey) ?? [:]
        var accounts = root["accounts"] as? [String: [String: Any]] ?? [:]
        let id = accountID(uid)
        var account = accounts[id] ?? Self.encode(values)
        account[key] = value
        accounts[id] = account
        root["accounts"] = accounts
        defaults.set(root, forKey: Self.storageKey)
        values[keyPath: path] = value
    }

    private func accountID(_ uid: Int32) -> String { "\(namespaceHash).\(uid)" }

    func groupStatusKey(_ uid: Int32, chatID: String) -> String {
        "chat.groupStatus.\(accountID(uid)).\(chatID)"
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
            CFGetTypeID(number) == CFBooleanGetTypeID()
        else { return nil }
        return number.boolValue
    }

    private static func decode(_ account: [String: Any]) -> ConversationDisplayValues {
        var result = ConversationDisplayValues()
        if let value = boolean(account["showThreadsInMessages"]) {
            result.showThreadsInMessages = value
        }
        if let value = boolean(account["showAllAvatars"]) { result.showAllAvatars = value }
        if let value = boolean(account["showDmDetails"]) { result.showDmDetails = value }
        result.resumeLastPosition = boolean(account["resumeLastPosition"]) ?? false
        result.showChatWindowTitle = boolean(account["showChatWindowTitle"]) ?? false
        result.pauseFollowingOnBlur = boolean(account["pauseFollowingOnBlur"]) ?? false
        result.hideBlockedGroupMessages = boolean(account["hideBlockedGroupMessages"]) ?? false
        if let ids = account["blockedGroupUsers"] as? [NSNumber] {
            result.blockedGroupUsers = Set(ids.map(\.int32Value))
        }
        return result
    }

    private static func encode(_ values: ConversationDisplayValues) -> [String: Any] {
        [
            "showThreadsInMessages": values.showThreadsInMessages,
            "showAllAvatars": values.showAllAvatars,
            "showDmDetails": values.showDmDetails,
            "resumeLastPosition": values.resumeLastPosition,
            "showChatWindowTitle": values.showChatWindowTitle,
            "pauseFollowingOnBlur": values.pauseFollowingOnBlur,
            "hideBlockedGroupMessages": values.hideBlockedGroupMessages,
        ]
    }
}

private struct ConversationDisplayValuesKey: EnvironmentKey {
    static let defaultValue = ConversationDisplayValues()
}

extension EnvironmentValues {
    var conversationDisplayValues: ConversationDisplayValues {
        get { self[ConversationDisplayValuesKey.self] }
        set { self[ConversationDisplayValuesKey.self] = newValue }
    }
}

struct ConversationDisplayPreferenceScope<Content: View>: View {
    @ObservedObject var preferences: ConversationDisplayPreferences
    @ViewBuilder var content: () -> Content

    var body: some View {
        content().environment(\.conversationDisplayValues, preferences.values)
    }
}
