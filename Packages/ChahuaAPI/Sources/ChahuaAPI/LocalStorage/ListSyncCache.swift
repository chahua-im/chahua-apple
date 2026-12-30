import Foundation
import GRDB

/// The durable projection and the replacement baseline, if one is in progress.
public struct ListSyncState: Equatable, Sendable {
    public let installedToken: String?
    public let stagingToken: String?
    public let installedChatSettings: ChatSettings?
    public let stagedChatSettings: ChatSettings?
    public let installedNotificationSettings: NotificationSettingsResponse?
    public let stagedNotificationSettings: NotificationSettingsResponse?
    public let installedSharedRevision: Int64?
    public let installedPersonalRevision: Int64?
    public let stagedSharedRevision: Int64?
    public let stagedPersonalRevision: Int64?

    public init(
        installedToken: String? = nil, stagingToken: String? = nil,
        installedChatSettings: ChatSettings? = nil, stagedChatSettings: ChatSettings? = nil,
        installedNotificationSettings: NotificationSettingsResponse? = nil,
        stagedNotificationSettings: NotificationSettingsResponse? = nil,
        installedSharedRevision: Int64? = nil, installedPersonalRevision: Int64? = nil,
        stagedSharedRevision: Int64? = nil, stagedPersonalRevision: Int64? = nil
    ) {
        self.installedToken = installedToken
        self.stagingToken = stagingToken
        self.installedChatSettings = installedChatSettings
        self.stagedChatSettings = stagedChatSettings
        self.installedNotificationSettings = installedNotificationSettings
        self.stagedNotificationSettings = stagedNotificationSettings
        self.installedSharedRevision = installedSharedRevision
        self.installedPersonalRevision = installedPersonalRevision
        self.stagedSharedRevision = stagedSharedRevision
        self.stagedPersonalRevision = stagedPersonalRevision
    }
}

public enum ListSyncRequest: Sendable {
    case forcedStart, installed, staged

    fileprivate var table: String {
        if case .staged = self { return "list_sync_stage" }
        return "cached_conversation"
    }
}

extension ChahuaLocalStore {
    public func listSyncState(epoch: Int64) async throws -> ListSyncState {
        try await database.read { db in
            guard try Self.readEpoch(db) == epoch else { throw CancellationError() }
            return try Self.readListSyncState(db)
        }
    }

    public func missingListPatchEntries(
        _ patches: [ListReadState], request: ListSyncRequest, epoch: Int64
    ) async throws -> [ConversationRef] {
        guard !patches.isEmpty else { return [] }
        return try await database.read { db in
            guard try Self.readEpoch(db) == epoch else { throw CancellationError() }
            return try patches.compactMap { patch in
                let key = patch.key
                guard try !Self.chatAccessRevoked(db, key.chatID),
                    try Bool.fetchOne(
                        db,
                        sql:
                            "SELECT EXISTS(SELECT 1 FROM \(request.table) WHERE chat_id = ? AND thread_id = ?)",
                        arguments: [key.chatID, key.threadID ?? ""]) == false
                else { return nil }
                return patch.state.conversation
            }
        }
    }

    /// A page and its cursor are always committed together. Even an explicit nil-cursor
    /// request must still describe the complete state it intends to replace.
    public func commitListDifference(
        _ page: ConversationDifference, expected: ListSyncState, request: ListSyncRequest,
        epoch: Int64, authorizedRejoins: Set<String> = []
    ) async throws -> SyncCommit {
        try await database.write { db in
            guard try Self.readEpoch(db) == epoch else { return .stale }
            guard try Self.readListSyncState(db) == expected else { return .mismatch }
            let from: String?
            switch request {
            case .forcedStart: from = nil
            case .installed:
                guard let token = expected.installedToken, expected.stagingToken == nil else {
                    return .mismatch
                }
                from = token
            case .staged:
                guard let token = expected.stagingToken else { return .mismatch }
                from = token
            }
            try Self.validateListDifference(page, from: from, expected: expected, request: request)
            let table = request.table
            var patched: [CachedConversation] = []
            for read in page.readOnlyPatches where try !Self.chatAccessRevoked(db, read.key.chatID)
            {
                guard let row = try Self.findListRow(db, key: read.key, table: table) else {
                    // A concurrent local list mutation may have removed a row after lookup.
                    return .mismatch
                }
                patched.append(try row.replacingListRead(read))
            }
            let encoder = JSONEncoder()
            try db.execute(sql: "INSERT OR IGNORE INTO list_sync_state (singleton) VALUES (1)")
            // Synchronously apply privacy restrictions even before a baseline is visible.
            if page.chatSettings != (expected.stagedChatSettings ?? expected.installedChatSettings)
            {
                try Self.invalidateCachedPolicy(
                    db, chatID: nil, policy: nil, settings: page.chatSettings)
            }
            if page.reset != nil {
                try db.execute(sql: "DELETE FROM list_sync_stage")
                try Self.writeListPageState(db, page, staging: true, encoder: encoder)
                return .committed
            }

            try Self.applyListEntries(
                db, chats: page.chats, threads: page.threads, staged: table == "list_sync_stage",
                authorizedRejoins: authorizedRejoins, chatSettings: page.chatSettings)
            for item in patched {
                // A read-only patch never clears a staged inline body or activity boundary.
                try db.execute(
                    sql:
                        "UPDATE \(table) SET archived = ?, payload = ? WHERE chat_id = ? AND thread_id = ?",
                    arguments: [
                        item.scope.archived, try item.encoded(db), item.key.chatID,
                        item.key.threadID ?? "",
                    ])
            }
            try Self.removeListRows(db, page.removed, table: table)
            if case .staged = request {
                if !page.complete {
                    try Self.writeListPageState(db, page, staging: true, encoder: encoder)
                    return .committed
                }
                try Self.promoteListStage(db)
            }
            try Self.writeListPageState(db, page, staging: false, encoder: encoder)
            return .committed
        }
    }

    /// Persist a selective lookup without advancing the token or changing an in-progress baseline.
    public func commitListEntries(
        _ entries: ConversationEntries, requested: Set<ConversationRef>, expected: ListSyncState,
        epoch: Int64, authorizedRejoins: Set<String>
    ) async throws -> SyncCommit {
        try await database.write { db in
            guard try Self.readEpoch(db) == epoch else { return .stale }
            guard try Self.readListSyncState(db) == expected else { return .mismatch }
            try entries.validateSelection(requested)
            guard
                entries.sharedRevision
                    >= (expected.stagedSharedRevision ?? expected.installedSharedRevision ?? 0),
                entries.personalRevision
                    >= (expected.stagedPersonalRevision ?? expected.installedPersonalRevision ?? 0)
            else { return .mismatch }
            try Self.applyListEntries(
                db, chats: entries.chats, threads: entries.threads, staged: false,
                authorizedRejoins: authorizedRejoins, chatSettings: nil)
            try Self.removeListRows(db, entries.removed, table: "cached_conversation")
            return .committed
        }
    }

    /// Live notification defaults participate in the same full-state response fence.
    public func cacheListNotificationSettings(
        _ settings: NotificationSettingsResponse, epoch: Int64
    ) async throws {
        try await database.write { db in
            guard try Self.readEpoch(db) == epoch else { return }
            let payload = try JSONEncoder().encode(settings)
            try db.execute(
                sql: """
                    INSERT INTO list_sync_state (singleton, installed_notification_settings) VALUES (1, ?)
                    ON CONFLICT(singleton) DO UPDATE SET
                        installed_notification_settings = excluded.installed_notification_settings,
                        staged_notification_settings = CASE WHEN staging_token IS NOT NULL
                            THEN excluded.installed_notification_settings ELSE staged_notification_settings END
                    """, arguments: [payload])
        }
    }

    public func cacheListReceipt(
        _ value: MessageID?, for key: ConversationKey, epoch: Int64
    ) async throws {
        try await database.write { db in
            guard try Self.readEpoch(db) == epoch else { return }
            for table in ["cached_conversation", "list_sync_stage"] {
                try db.execute(
                    sql: """
                        UPDATE \(table) SET payload =
                            CAST(json_set(CAST(payload AS TEXT), '$.peerLastReadMessageId', ?) AS BLOB)
                        WHERE chat_id = ? AND thread_id = ?
                        """, arguments: [value?.description, key.chatID, key.threadID ?? ""])
            }
        }
    }

    /// A receipt-sharing revocation must survive restart and baseline promotion.
    public func clearCachedListReceipts(epoch: Int64) async throws {
        try await database.write { db in
            guard try Self.readEpoch(db) == epoch else { return }
            for table in ["cached_conversation", "list_sync_stage"] {
                try db.execute(
                    sql: """
                        UPDATE \(table) SET payload =
                            CAST(json_remove(CAST(payload AS TEXT), '$.peerLastReadMessageId') AS BLOB)
                        """)
            }
        }
    }

    /// Legacy scans cannot advance a projection described by a native token.
    public func invalidateListSync(epoch: Int64) async throws {
        try await database.write { db in
            guard try Self.readEpoch(db) == epoch else { return }
            try Self.discardListBaseline(db)
        }
    }

    static func discardListBaseline(_ db: Database) throws {
        try db.execute(
            sql: """
                DELETE FROM list_sync_stage;
                UPDATE list_sync_state SET installed_token = NULL, staging_token = NULL,
                    installed_shared_revision = NULL, installed_personal_revision = NULL,
                    staged_shared_revision = NULL, staged_personal_revision = NULL,
                    staged_chat_settings = NULL, staged_notification_settings = NULL WHERE singleton = 1;
                """)
    }

    private static func readListSyncState(_ db: Database) throws -> ListSyncState {
        guard
            let row = try Row.fetchOne(db, sql: "SELECT * FROM list_sync_state WHERE singleton = 1")
        else { return ListSyncState() }
        let decoder = JSONDecoder()
        return try ListSyncState(
            installedToken: row["installed_token"], stagingToken: row["staging_token"],
            installedChatSettings: (row["installed_chat_settings"] as Data?).map {
                try decoder.decode(ChatSettings.self, from: $0)
            },
            stagedChatSettings: (row["staged_chat_settings"] as Data?).map {
                try decoder.decode(ChatSettings.self, from: $0)
            },
            installedNotificationSettings: (row["installed_notification_settings"] as Data?).map {
                try decoder.decode(NotificationSettingsResponse.self, from: $0)
            },
            stagedNotificationSettings: (row["staged_notification_settings"] as Data?).map {
                try decoder.decode(NotificationSettingsResponse.self, from: $0)
            },
            installedSharedRevision: row["installed_shared_revision"],
            installedPersonalRevision: row["installed_personal_revision"],
            stagedSharedRevision: row["staged_shared_revision"],
            stagedPersonalRevision: row["staged_personal_revision"])
    }

    private static func writeListPageState(
        _ db: Database, _ page: ConversationDifference, staging: Bool, encoder: JSONEncoder
    ) throws {
        let sql =
            staging
            ? """
            UPDATE list_sync_state SET staging_token = ?, staged_chat_settings = ?,
                staged_notification_settings = ?, staged_shared_revision = ?, staged_personal_revision = ?
            WHERE singleton = 1
            """
            : """
            UPDATE list_sync_state SET installed_token = ?, installed_chat_settings = ?,
                installed_notification_settings = ?, installed_shared_revision = ?, installed_personal_revision = ?,
                staging_token = NULL, staged_chat_settings = NULL, staged_notification_settings = NULL,
                staged_shared_revision = NULL, staged_personal_revision = NULL
            WHERE singleton = 1
            """
        try db.execute(
            sql: sql,
            arguments: [
                page.cursor, try encoder.encode(page.chatSettings),
                try encoder.encode(page.notificationSettings), page.sharedRevision,
                page.personalRevision,
            ])
    }

    private static func applyListEntries(
        _ db: Database, chats: [ChatEntry], threads: [ThreadEntry], staged: Bool,
        authorizedRejoins: Set<String>, chatSettings: ChatSettings?
    ) throws {
        // Only a fresh request that confirms a main chat can lift an access fence.
        for chat in chats where authorizedRejoins.contains(chat.id) {
            try db.execute(
                sql:
                    "UPDATE cached_scope SET access_revoked = 0 WHERE chat_id = ? AND thread_id = ''",
                arguments: [chat.id])
        }
        func write(_ item: CachedConversation, message: MessageResponse?) throws {
            if staged {
                try stageListRow(db, item, message: message)
            } else {
                try upsertConversation(db, item)
                if let message { try seedListMessage(db, message, key: item.key) }
            }
        }
        for chat in chats where try !chatAccessRevoked(db, chat.id) {
            if chat.kind == .group {
                let context = try scopeContext(db, .init(chatID: chat.id))
                if context?.policy != chat.membershipMessagePolicy
                    || (chatSettings != nil && context?.settings != chatSettings)
                {
                    try invalidateCachedPolicy(
                        db, chatID: chat.id, policy: chat.membershipMessagePolicy,
                        settings: chatSettings)
                }
            }
            try write(.chat(chat.listItem), message: chat.lastMessage)
        }
        for thread in threads {
            try write(.thread(thread.listItem), message: thread.lastReply)
        }
    }

    private static func promoteListStage(_ db: Database) throws {
        // Re-encode against live policies and tombstones, not the enumeration snapshot.
        try db.execute(sql: "DELETE FROM cached_conversation")
        let decoder = JSONDecoder()
        let rows = try Row.fetchCursor(db, sql: "SELECT * FROM list_sync_stage")
        while let row = try rows.next() {
            let thread: String = row["thread_id"]
            let item = try decodeConversation(row, isChat: thread.isEmpty)
            try upsertConversation(db, item)
            if let payload: Data = row["latest_message"] {
                let message = try decoder.decode(MessageResponse.self, from: payload)
                try seedListMessage(db, message, key: item.key)
            }
        }
        for scope in [
            CachedListScope.activeChats, .archivedChats, .activeThreads, .archivedThreads,
        ] {
            try db.execute(
                sql: """
                    INSERT INTO cached_list (scope, complete, fetched_at) VALUES (?, 1, ?)
                    ON CONFLICT(scope) DO UPDATE SET complete = 1, fetched_at = excluded.fetched_at
                    """, arguments: [scope.rawValue, Date().timeIntervalSince1970])
        }
        try db.execute(sql: "DELETE FROM list_sync_stage")
    }

    private static func stageListRow(
        _ db: Database, _ item: CachedConversation, message: MessageResponse?
    ) throws {
        guard try !chatAccessRevoked(db, item.key.chatID) else { return }
        let payload = try message.flatMap { try sanitizedListMessage(db, $0) }
            .map { try JSONEncoder().encode($0) }
        try db.execute(
            sql: """
                INSERT INTO list_sync_stage VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(chat_id, thread_id) DO UPDATE SET archived = excluded.archived,
                    activity = excluded.activity, payload = excluded.payload,
                    latest_message = excluded.latest_message
                """,
            arguments: [
                item.key.chatID, item.key.threadID ?? "", item.scope.archived,
                item.activity, try item.encoded(db), payload,
            ])
    }

    static func findListRow(_ db: Database, key: ConversationKey, table: String) throws
        -> CachedConversation?
    {
        try Row.fetchOne(
            db, sql: "SELECT payload FROM \(table) WHERE chat_id = ? AND thread_id = ?",
            arguments: [key.chatID, key.threadID ?? ""]
        ).map { try decodeConversation($0, isChat: key.threadID == nil) }
    }

    private static func removeListRows(_ db: Database, _ removed: [ConversationRef], table: String)
        throws
    {
        for reference in removed {
            if let thread = reference.threadId {
                try db.execute(
                    sql: "DELETE FROM \(table) WHERE chat_id = ? AND thread_id = ?",
                    arguments: [reference.chatId, thread.description])
            } else {
                try db.execute(
                    sql: "DELETE FROM \(table) WHERE chat_id = ?", arguments: [reference.chatId])
            }
        }
    }

    private static func validateListDifference(
        _ page: ConversationDifference, from: String?, expected: ListSyncState,
        request: ListSyncRequest
    ) throws {
        guard !page.cursor.isEmpty, page.sharedRevision >= 0, page.personalRevision >= 0
        else { throw LocalStorageError.corruptRecord }
        if page.reset != nil {
            guard !page.complete, page.chats.isEmpty, page.threads.isEmpty,
                page.unreadStates.isEmpty, page.removed.isEmpty
            else { throw LocalStorageError.corruptRecord }
            return
        }
        let shared: Int64?
        let personal: Int64?
        switch request {
        case .staged:
            shared = expected.stagedSharedRevision
            personal = expected.stagedPersonalRevision
        case .installed, .forcedStart:
            shared = expected.installedSharedRevision
            personal = expected.installedPersonalRevision
        }
        guard let from, page.complete || page.cursor != from,
            page.sharedRevision >= (shared ?? 0), page.personalRevision >= (personal ?? 0)
        else { throw LocalStorageError.corruptRecord }
        _ = try listKeys(chats: page.chats, threads: page.threads, removed: page.removed)
        var patches = Set<ConversationRef>()
        for patch in page.unreadStates {
            guard patch.isValid, patches.insert(patch.state.conversation).inserted
            else { throw LocalStorageError.corruptRecord }
        }
    }
}

extension ConversationEntries {
    public func validateSelection(_ requested: Set<ConversationRef>) throws {
        guard sharedRevision >= 0, personalRevision >= 0,
            try listKeys(chats: chats, threads: threads, removed: removed) == requested
        else { throw LocalStorageError.corruptRecord }
    }
}

private func listKeys(chats: [ChatEntry], threads: [ThreadEntry], removed: [ConversationRef]) throws
    -> Set<ConversationRef>
{
    let removedParents = Set(removed.lazy.filter { $0.threadId == nil }.map(\.chatId))
    var keys = Set<ConversationRef>()
    for chat in chats {
        guard chat.read.state.category == (chat.kind == .group ? .group : .dm), chat.read.isValid,
            chat.lastMessage.map({ $0.chatId == chat.id && $0.replyRootId == nil }) ?? true,
            !removedParents.contains(chat.id), keys.insert(chat.read.state.conversation).inserted
        else { throw LocalStorageError.corruptRecord }
    }
    for thread in threads {
        let key = thread.read.state.conversation
        guard thread.read.state.category == .thread, thread.read.isValid,
            key.threadId == thread.threadRootMessage.id, thread.replyCount >= 0,
            thread.lastReply.map({
                $0.chatId == key.chatId && $0.replyRootId == key.threadId?.description
            }) ?? true,
            !removedParents.contains(key.chatId), keys.insert(key).inserted
        else { throw LocalStorageError.corruptRecord }
    }
    for reference in removed {
        guard validListChatID(reference.chatId), keys.insert(reference).inserted
        else { throw LocalStorageError.corruptRecord }
    }
    return keys
}

private func validListChatID(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
}

extension ListReadState {
    fileprivate var isValid: Bool {
        validListChatID(key.chatID) && state.unreadMessageCount >= 0
            && (key.threadID == nil ? state.category != .thread : state.category == .thread)
    }
}

extension CachedConversation {
    fileprivate func replacingListRead(_ read: ListReadState) throws -> Self {
        let state = read.state
        let counts = state.readState
        switch self {
        case .chat(let item):
            guard state.category == (item.kind == .group ? .group : .dm)
            else { throw LocalStorageError.corruptRecord }
            return .chat(
                .init(
                    id: item.id, name: item.name, avatar: item.avatar,
                    lastMessageAt: item.lastMessageAt,
                    unreadCount: counts.unreadCount, unreadMentions: counts.unreadMentions,
                    unreadReactions: counts.unreadReactions,
                    lastReadMessageId: state.lastReadMessageId,
                    peerLastReadMessageId: read.peerLastReadMessageId,
                    lastMessage: item.lastMessage,
                    mutedUntil: state.mutedUntil, muteOverride: state.muteOverride,
                    isMuted: state.muted,
                    archived: state.archived, kind: item.kind, peer: item.peer,
                    membershipMessagePolicy: item.membershipMessagePolicy,
                    reactionsReadAt: state.reactionsReadAt))
        case .thread(let item):
            return .thread(
                .init(
                    chatId: item.chatId, chatName: item.chatName, chatAvatar: item.chatAvatar,
                    threadRootMessage: item.threadRootMessage, peer: item.peer,
                    lastReply: item.lastReply,
                    replyCount: item.replyCount, lastReplyAt: item.lastReplyAt,
                    unreadCount: counts.unreadCount, unreadMentions: counts.unreadMentions,
                    unreadReactions: counts.unreadReactions,
                    lastReadMessageId: state.lastReadMessageId,
                    peerLastReadMessageId: read.peerLastReadMessageId, chatKind: item.chatKind,
                    subscribedAt: item.subscribedAt, archived: state.archived,
                    reactionsReadAt: state.reactionsReadAt,
                    // Archived list summaries report effective silence, not the saved setting.
                    isMuted: state.archived ? nil : state.muted))
        }
    }
}
