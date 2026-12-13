import CoreFoundation
import Foundation
import GRDB

func migrateLocalStorage(_ queue: DatabaseQueue) throws {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("v1_drafts_outbox") { db in
        try db.execute(
            sql: """
                CREATE TABLE local_conversation (
                    chat_id TEXT PRIMARY KEY NOT NULL,
                    revision INTEGER NOT NULL DEFAULT 0,
                    next_enqueue_sequence INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE draft (
                    chat_id TEXT PRIMARY KEY NOT NULL REFERENCES local_conversation(chat_id),
                    text TEXT NOT NULL,
                    edit_revision INTEGER NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE TABLE outgoing_message (
                    client_generated_id TEXT PRIMARY KEY NOT NULL,
                    chat_id TEXT NOT NULL REFERENCES local_conversation(chat_id),
                    sender_id INTEGER NOT NULL,
                    text TEXT NOT NULL,
                    enqueued_at REAL NOT NULL,
                    enqueue_sequence INTEGER NOT NULL,
                    dispatch_order INTEGER NOT NULL,
                    state TEXT NOT NULL CHECK(state IN ('queued','sending','failed')),
                    UNIQUE(chat_id, enqueue_sequence)
                );
                CREATE INDEX outgoing_dispatch ON outgoing_message(chat_id, dispatch_order);
                """)
    }
    // Shipped before thread-scoped storage. Keep its identity registered so
    // those databases are not mistaken for an unsupported future schema.
    migrator.registerMigration("v2_reply_context", migrate: addLocalReplyContext)
    migrator.registerMigration("v2_thread_conversations") { db in
        // The empty SQL thread identifier represents the parent conversation only.
        // Rebuild rather than mutate primary keys so existing drafts and outbox order survive.
        try db.execute(
            sql: """
                CREATE TABLE local_conversation_v2 (
                    chat_id TEXT NOT NULL,
                    thread_id TEXT NOT NULL DEFAULT '',
                    revision INTEGER NOT NULL DEFAULT 0,
                    next_enqueue_sequence INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(chat_id, thread_id)
                );
                CREATE TABLE draft_v2 (
                    chat_id TEXT NOT NULL,
                    thread_id TEXT NOT NULL DEFAULT '',
                    text TEXT NOT NULL,
                    edit_revision INTEGER NOT NULL,
                    updated_at REAL NOT NULL,
                    reply_to_message BLOB,
                    PRIMARY KEY(chat_id, thread_id),
                    FOREIGN KEY(chat_id, thread_id) REFERENCES local_conversation(chat_id, thread_id)
                );
                CREATE TABLE outgoing_message_v2 (
                    client_generated_id TEXT PRIMARY KEY NOT NULL,
                    chat_id TEXT NOT NULL,
                    thread_id TEXT NOT NULL DEFAULT '',
                    sender_id INTEGER NOT NULL,
                    text TEXT NOT NULL,
                    enqueued_at REAL NOT NULL,
                    enqueue_sequence INTEGER NOT NULL,
                    dispatch_order INTEGER NOT NULL,
                    state TEXT NOT NULL CHECK(state IN ('queued','sending','failed')),
                    reply_to_message BLOB,
                    UNIQUE(chat_id, thread_id, enqueue_sequence),
                    FOREIGN KEY(chat_id, thread_id) REFERENCES local_conversation(chat_id, thread_id)
                );
                INSERT INTO local_conversation_v2
                    SELECT chat_id, '', revision, next_enqueue_sequence FROM local_conversation;
                INSERT INTO draft_v2
                    SELECT chat_id, '', text, edit_revision, updated_at, reply_to_message FROM draft;
                INSERT INTO outgoing_message_v2
                    SELECT client_generated_id, chat_id, '', sender_id, text, enqueued_at,
                           enqueue_sequence, dispatch_order, state, reply_to_message FROM outgoing_message;
                DROP TABLE draft;
                DROP TABLE outgoing_message;
                DROP TABLE local_conversation;
                ALTER TABLE local_conversation_v2 RENAME TO local_conversation;
                ALTER TABLE draft_v2 RENAME TO draft;
                ALTER TABLE outgoing_message_v2 RENAME TO outgoing_message;
                CREATE INDEX outgoing_dispatch ON outgoing_message(chat_id, thread_id, dispatch_order);
                """)
    }
    migrator.registerMigration("v3_reply_context", migrate: addLocalReplyContext)
    migrator.registerMigration("v4_blocked_image_outbox") { db in
        try db.execute(
            sql: """
                ALTER TABLE outgoing_message ADD COLUMN is_blocked INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE outgoing_message ADD COLUMN edit_revision INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE outgoing_message ADD COLUMN updated_at REAL NOT NULL DEFAULT 0;
                ALTER TABLE outgoing_message ADD COLUMN compression_enabled INTEGER NOT NULL DEFAULT 1;
                ALTER TABLE outgoing_message ADD COLUMN dispatch_claimed INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE outgoing_message ADD COLUMN attachments BLOB NOT NULL DEFAULT X'5B5D';
                UPDATE outgoing_message SET
                    dispatch_order = enqueue_sequence,
                    updated_at = enqueued_at,
                    dispatch_claimed = CASE WHEN state IN ('sending', 'failed') THEN 1 ELSE 0 END;
                CREATE UNIQUE INDEX outgoing_blocked_tail
                    ON outgoing_message(chat_id, thread_id) WHERE is_blocked = 1;
                CREATE INDEX outgoing_fifo ON outgoing_message(chat_id, thread_id, enqueue_sequence);
                DROP INDEX outgoing_dispatch;

                INSERT INTO outgoing_message
                    (client_generated_id, chat_id, thread_id, sender_id, text, enqueued_at,
                     enqueue_sequence, dispatch_order, state, reply_to_message,
                     is_blocked, edit_revision, updated_at)
                SELECT lower(hex(randomblob(16))), d.chat_id, d.thread_id,
                       COALESCE((SELECT sender_id FROM outgoing_message o
                           WHERE o.chat_id = d.chat_id AND o.thread_id = d.thread_id
                           ORDER BY enqueue_sequence DESC LIMIT 1), 0),
                       d.text, d.updated_at, c.next_enqueue_sequence, c.next_enqueue_sequence,
                       'queued', d.reply_to_message, 1, d.edit_revision, d.updated_at
                FROM draft d JOIN local_conversation c
                    ON c.chat_id = d.chat_id AND c.thread_id = d.thread_id
                WHERE d.text != '' OR d.reply_to_message IS NOT NULL;
                UPDATE local_conversation SET next_enqueue_sequence = next_enqueue_sequence + 1
                    WHERE EXISTS (SELECT 1 FROM outgoing_message o
                        WHERE o.chat_id = local_conversation.chat_id
                        AND o.thread_id = local_conversation.thread_id AND o.is_blocked = 1);

                CREATE TABLE draft_revision (
                    chat_id TEXT NOT NULL,
                    thread_id TEXT NOT NULL DEFAULT '',
                    edit_revision INTEGER NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY(chat_id, thread_id),
                    FOREIGN KEY(chat_id, thread_id) REFERENCES local_conversation(chat_id, thread_id)
                );
                INSERT INTO draft_revision SELECT chat_id, thread_id, edit_revision, updated_at FROM draft;
                DROP TABLE draft;
                """)
    }
    migrator.registerMigration("v5_sticker_outbox") { db in
        // A nil snapshot is an existing text/image message; a snapshot carries the
        // sticker identity and media required both for dispatch and offline display.
        try db.execute(sql: "ALTER TABLE outgoing_message ADD COLUMN sticker BLOB")
    }
    migrator.registerMigration("v6_forwarding_outbox") { db in
        // Existing ordinary messages remain ordinary; forwarded snapshots are immutable payloads.
        try db.execute(sql: "ALTER TABLE outgoing_message ADD COLUMN forward_request BLOB")
    }
    migrator.registerMigration("v7_speaking_restriction") { db in
        try db.execute(sql: "ALTER TABLE outgoing_message ADD COLUMN speaking_restriction TEXT")
    }
    migrator.registerMigration("v8_outgoing_intents") { db in
        try db.execute(
            sql: """
                ALTER TABLE outgoing_message ADD COLUMN frozen_create BLOB;
                ALTER TABLE outgoing_message ADD COLUMN intent_attachments BLOB;
                ALTER TABLE outgoing_message ADD COLUMN confirmed_message BLOB;
                ALTER TABLE outgoing_message ADD COLUMN is_published INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE outgoing_message ADD COLUMN is_cancelled INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE outgoing_message ADD COLUMN acknowledged_revision INTEGER NOT NULL DEFAULT -1;
                ALTER TABLE outgoing_message ADD COLUMN claimed_patch BLOB;
                ALTER TABLE outgoing_message ADD COLUMN mutation_retryable INTEGER NOT NULL DEFAULT 0;
                """)
    }
    migrator.registerMigration("v9_link_preview_intents") { db in
        // Blocked drafts and released messages share the same durable intent payload.
        try db.execute(sql: "ALTER TABLE outgoing_message ADD COLUMN metadata BLOB")
    }
    migrator.registerMigration("v10_simple_outbox") { db in
        // The old draft/outbox shared mutation state cannot be carried forward.
        try db.execute(
            sql: """
                DROP TABLE outgoing_message;
                DROP TABLE draft_revision;
                DROP TABLE local_conversation;

                CREATE TABLE draft (
                    chat_id TEXT NOT NULL,
                    thread_id TEXT NOT NULL DEFAULT '',
                    content BLOB NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY(chat_id, thread_id)
                );
                CREATE TABLE outgoing_message (
                    client_generated_id TEXT PRIMARY KEY NOT NULL,
                    chat_id TEXT NOT NULL,
                    thread_id TEXT NOT NULL DEFAULT '',
                    position INTEGER NOT NULL,
                    state TEXT NOT NULL CHECK(state IN ('pending','sending','failed')),
                    content BLOB NOT NULL,
                    failure BLOB,
                    created_at REAL NOT NULL,
                    CHECK ((state='failed')=(failure IS NOT NULL)),
                    UNIQUE(chat_id, thread_id, position)
                );
                CREATE UNIQUE INDEX outgoing_one_sending
                    ON outgoing_message(chat_id, thread_id) WHERE state='sending';
                """)
    }
    migrator.registerMigration("v11_conversation_cache", migrate: addConversationCache)
    migrator.registerMigration("v12_outbox_retry_deadline") { db in
        try db.execute(sql: "ALTER TABLE outgoing_message ADD COLUMN retry_not_before REAL")
    }
    migrator.registerMigration("v13_message_sync") { db in
        try db.execute(
            sql: """
                CREATE TABLE sync_checkpoint (
                    chat_id TEXT PRIMARY KEY NOT NULL, cursor TEXT NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE sync_latest (
                    chat_id TEXT NOT NULL, thread_id TEXT NOT NULL, PRIMARY KEY (chat_id, thread_id)
                ) WITHOUT ROWID;
                """)
    }
    migrator.registerMigration("v14_list_sync") { db in
        try db.execute(
            sql: """
                CREATE TABLE list_sync_state (
                    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
                    installed_token TEXT, staging_token TEXT,
                    installed_chat_settings BLOB, staged_chat_settings BLOB,
                    installed_notification_settings BLOB, staged_notification_settings BLOB
                );
                INSERT INTO list_sync_state(singleton) VALUES (1);
                CREATE TABLE list_sync_stage (
                    chat_id TEXT NOT NULL, thread_id TEXT NOT NULL,
                    archived INTEGER NOT NULL, activity REAL NOT NULL, payload BLOB NOT NULL,
                    latest_message BLOB,
                    PRIMARY KEY(chat_id, thread_id)
                ) WITHOUT ROWID;
                """)
    }
    migrator.registerMigration("v15_attachment_state", migrate: migrateAttachmentStates)
    migrator.registerMigration("v16_native_list_entries") { db in
        // Only the account-list protocol changed; keep the installed offline view and history.
        for column in [
            "installed_shared_revision", "installed_personal_revision",
            "staged_shared_revision", "staged_personal_revision",
        ] {
            try db.execute(sql: "ALTER TABLE list_sync_state ADD COLUMN \(column) INTEGER")
        }
        try ChahuaLocalStore.discardListBaseline(db)
    }
    let superseded = try queue.read { db in
        // SQLite can coerce non-text values to String. A malformed ledger is
        // an error, not evidence that a newer client migrated this database.
        if try db.tableExists("grdb_migrations") {
            let columns = try db.columns(in: "grdb_migrations")
            guard columns.count == 1, columns.first?.name == "identifier",
                try db.primaryKey("grdb_migrations").columns == ["identifier"],
                try Bool.fetchOne(
                    db,
                    sql: """
                        SELECT EXISTS(
                            SELECT 1 FROM grdb_migrations
                            WHERE typeof(identifier) != 'text' OR length(identifier) = 0
                        )
                        """) == false
            else { throw LocalStorageError.corruptRecord }
        }
        return try migrator.hasBeenSuperseded(db)
    }
    if superseded { try queue.erase() }
    try migrator.migrate(queue)
}

private func addConversationCache(_ db: Database) throws {
    try db.execute(
        sql: """
            CREATE TABLE cache_meta (
                singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
                epoch INTEGER NOT NULL
            );
            INSERT INTO cache_meta VALUES (1, 0);
            CREATE TABLE cached_list (
                scope TEXT PRIMARY KEY NOT NULL,
                complete INTEGER NOT NULL,
                fetched_at REAL NOT NULL
            );
            CREATE TABLE cached_conversation (
                chat_id TEXT NOT NULL, thread_id TEXT NOT NULL,
                archived INTEGER NOT NULL, activity REAL NOT NULL, payload BLOB NOT NULL,
                PRIMARY KEY(chat_id, thread_id)
            ) WITHOUT ROWID;
            CREATE INDEX cached_conversation_activity
                ON cached_conversation(archived, thread_id = '', activity DESC, chat_id, thread_id);
            CREATE TABLE cached_message (
                chat_id TEXT NOT NULL, message_id BLOB NOT NULL,
                payload BLOB NOT NULL, reply_to_id BLOB,
                PRIMARY KEY(chat_id, message_id)
            ) WITHOUT ROWID;
            CREATE INDEX cached_message_reply ON cached_message(chat_id, reply_to_id)
                WHERE reply_to_id IS NOT NULL;
            CREATE TABLE cached_member (
                chat_id TEXT NOT NULL, thread_id TEXT NOT NULL, message_id BLOB NOT NULL,
                PRIMARY KEY(chat_id, thread_id, message_id),
                FOREIGN KEY(chat_id, message_id) REFERENCES cached_message(chat_id, message_id) ON DELETE CASCADE
            ) WITHOUT ROWID;
            CREATE INDEX cached_member_body ON cached_member(chat_id, message_id);
            CREATE TABLE cached_segment (
                chat_id TEXT NOT NULL, thread_id TEXT NOT NULL, lo BLOB NOT NULL, hi BLOB NOT NULL,
                reaches_oldest INTEGER NOT NULL, was_latest INTEGER NOT NULL,
                PRIMARY KEY(chat_id, thread_id, lo)
            ) WITHOUT ROWID;
            CREATE TABLE cached_scope (
                chat_id TEXT NOT NULL, thread_id TEXT NOT NULL,
                policy BLOB, settings BLOB, last_write_decision INTEGER, write_peer_id INTEGER,
                verified_empty INTEGER NOT NULL DEFAULT 0,
                access_revoked INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(chat_id, thread_id)
            ) WITHOUT ROWID;
            CREATE INDEX cached_scope_write_peer ON cached_scope(write_peer_id) WHERE write_peer_id IS NOT NULL;
            CREATE TABLE cached_tombstone (
                chat_id TEXT NOT NULL, message_id BLOB NOT NULL,
                PRIMARY KEY(chat_id, message_id)
            ) WITHOUT ROWID;
            CREATE TABLE pending_read (
                chat_id TEXT NOT NULL, thread_id TEXT NOT NULL, base_id BLOB, target_id BLOB NOT NULL,
                PRIMARY KEY(chat_id, thread_id)
            ) WITHOUT ROWID;
            """)
}

private func addLocalReplyContext(_ db: Database) throws {
    // Both shipped histories converge here: replies preceded threads on older
    // installs, while newer installs added replies after the thread migration.
    // Fully upgraded stores have already replaced draft with a blocked outbox item.
    for table in ["draft", "outgoing_message"] where try db.tableExists(table) {
        if try !db.columns(in: table).contains(where: { $0.name == "reply_to_message" }) {
            try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN reply_to_message BLOB")
        }
    }
}

private func migrateAttachmentStates(_ db: Database) throws {
    // Full records live in cached messages, staged latest-message sidecars, and
    // durable forwarding sources inside outbox content. Compact previews also
    // occur in draft replies and installed/staged conversation payloads. Migrate
    // all six Codable columns recursively so nested reply/forward projections
    // cannot turn a known unavailable attachment into an available one. The v10
    // outbox has local upload slots, not LocalEditAttachment.server references;
    // preserve those slots, upload IDs, paths, order, and all unrelated JSON.
    // This is a one-time disk migration, not a legacy wire decoding alias.
    let payloads: [(table: String, keys: [String], columns: [String])] = [
        ("draft", ["chat_id", "thread_id"], ["content"]),
        ("outgoing_message", ["client_generated_id"], ["content"]),
        ("cached_message", ["chat_id", "message_id"], ["payload"]),
        ("cached_conversation", ["chat_id", "thread_id"], ["payload"]),
        ("list_sync_stage", ["chat_id", "thread_id"], ["payload", "latest_message"]),
    ]
    for (table, keys, columns) in payloads {
        let selection = (keys + columns).joined(separator: ", ")
        let rows = try Row.fetchCursor(db, sql: "SELECT \(selection) FROM \(table)")
        while let row = try rows.next() {
            for column in columns {
                guard let data: Data = row[column] else { continue }
                var changed = false
                let migrated = try migrateAttachmentJSON(
                    JSONSerialization.jsonObject(with: data), changed: &changed)
                guard changed else { continue }
                let predicate = keys.map { "\($0) = ?" }.joined(separator: " AND ")
                var arguments: [DatabaseValue] = [
                    try JSONSerialization.data(withJSONObject: migrated).databaseValue
                ]
                arguments.append(contentsOf: keys.map { row[$0] as DatabaseValue })
                try db.execute(
                    sql: "UPDATE \(table) SET \(column) = ? WHERE \(predicate)",
                    arguments: StatementArguments(arguments))
            }
        }
    }
}

private func migrateAttachmentJSON(_ value: Any, changed: inout Bool) throws -> Any {
    if let values = value as? [Any] {
        return try values.map { try migrateAttachmentJSON($0, changed: &changed) }
    }
    guard var object = value as? [String: Any] else { return value }
    for (key, child) in object {
        object[key] = try migrateAttachmentJSON(child, changed: &changed)
    }
    guard object["kind"] is String, let legacy = object["unavailable"] else { return object }
    if ["id", "url", "size", "fileName"].allSatisfy({ object[$0] != nil }) {
        guard let flag = legacy as? NSNumber,
            CFGetTypeID(flag) == CFBooleanGetTypeID()
        else { throw LocalStorageError.corruptRecord }
        if object["state"] == nil {
            object["state"] = flag.boolValue ? "unavailable" : "available"
        }
    } else if object.keys.contains(where: { $0 != "kind" && $0 != "unavailable" }) {
        return object
    }
    object.removeValue(forKey: "unavailable")
    changed = true
    return object
}
