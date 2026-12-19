import Fluent
import SQLKit

/// Replication storage migrations, registered through the model like other backend migrations.
extension ReplicationOutbox: Migratable {
    static var migrations: [any Fluent.Migration] {
        Migration()
        AddBlockedReason()
    }

    struct AddBlockedReason: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(ReplicationOutbox.schema).field("blocked_reason", .string).update()
        }
        func revert(on database: any Database) async throws {
            try await database.schema(ReplicationOutbox.schema).deleteField("blocked_reason").update()
        }
    }

    /// Creates durable events, mappings, the scheduling index, and delivery sequence.
    struct Migration: AsyncMigration {
        /// Retains the migration identifier used before adopting the model migration convention.
        var name: String { "VaporBackend.CreateReplicationOutbox" }
        /// Creates replication storage atomically, tolerating objects left by an interrupted migration.
        ///
        /// - Throws: An error when the database cannot execute the required PostgreSQL operations.
        func prepare(on database: any Database) async throws {
            try await database.transaction { db in
                guard let sql = db as? any SQLDatabase else {
                    throw ReplicationDatabaseError.postgresRequired
                }
                // Fluent has no sequence API. Reuse an existing sequence without resetting delivery generations.
                try await sql.raw("CREATE SEQUENCE IF NOT EXISTS replication_delivery_sequence AS bigint").run()
                try await db.schema(ReplicationOutbox.schema)
                    .id()
                    .field("kind", .string, .required)
                    .field("entity_id", .uuid, .required)
                    .field("operation", .string, .required)
                    .field("remote_root", .string)
                    .field("delete_paths", .array(of: .string), .required)
                    .field("attempts", .int, .required)
                    .field("next_attempt_at", .datetime, .required)
                    .field("created_at", .datetime)
                    .ignoreExisting()
                    .create()
                // Fluent and SQLKit do not expose idempotent ordinary-index creation.
                try await sql.raw("""
                    CREATE INDEX IF NOT EXISTS replication_outbox_schedule_idx
                    ON replication_outbox (next_attempt_at, created_at)
                    """).run()
                try await db.schema(FirebaseDocumentMapping.schema)
                    .id()
                    .field("kind", .string, .required)
                    .field("entity_id", .uuid, .required)
                    .field("document_id", .string, .required)
                    .unique(on: "kind", "entity_id")
                    .unique(on: "kind", "document_id")
                    .ignoreExisting()
                    .create()
            }
        }
        /// Drops replication storage and its delivery sequence.
        ///
        /// - Warning: Reverting discards queued work and mappings. It does not remove remote documents or generation markers.
        func revert(on database: any Database) async throws {
            try await database.transaction { db in
                guard let sql = db as? any SQLDatabase else {
                    throw ReplicationDatabaseError.postgresRequired
                }
                try await db.schema(FirebaseDocumentMapping.schema).delete()
                try await db.schema(ReplicationOutbox.schema).delete()
                try await sql.raw("DROP SEQUENCE replication_delivery_sequence").run()
            }
        }
    }
}

/// Migration failures caused by an unsupported database adapter.
private enum ReplicationDatabaseError: Error {
    case postgresRequired
}
