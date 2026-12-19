@testable import VaporBackend
import Fluent
import FluentPostgresDriver
import SQLKit
import Vapor

/// Populates the original replication schema and migration history before current application setup.
func prepareLegacyReplicationStorage() async throws -> UUID {
    _ = try requireTestDatabaseURL()
    let app = try await makeTestApplication()
    do {
        try app.databases.use(.postgres(url: requireTestDatabaseURL()), as: .psql)
        app.migrations.add(LegacyReplicationMigration())
        try await app.autoMigrate()
        guard let sql = app.db as? any SQLDatabase else { throw Abort(.internalServerError) }
        let id = UUID()
        try await sql.insert(into: "replication_outbox")
            .columns("id", "kind", "entity_id", "operation", "delete_paths", "attempts", "next_attempt_at")
            .values(UUID(), "collection", id, "update", [String](), 0, Date()).run()
        try await sql.insert(into: "firebase_document_mappings")
            .columns("id", "kind", "entity_id", "document_id")
            .values(UUID(), "collection", id, "legacy-collection").run()
        try await sql.select().column(SQLFunction("nextval", args: SQLLiteral.string("replication_delivery_sequence"))).run()
        try await app.asyncShutdown()
        return id
    } catch {
        try? await app.autoRevert()
        try await app.asyncShutdown()
        throw error
    }
}

/// Frozen pre-model-registration schema, intentionally independent of the current migration implementation.
private struct LegacyReplicationMigration: AsyncMigration {
    var name: String { "VaporBackend.CreateReplicationOutbox" }

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw Abort(.internalServerError) }
            // Fluent has no sequence schema API. The fence must keep increasing across transaction rollbacks.
            try await sql.raw("CREATE SEQUENCE replication_delivery_sequence AS bigint").run()
            try await database.schema("replication_outbox")
                .id()
                .field("kind", .string, .required)
                .field("entity_id", .uuid, .required)
                .field("operation", .string, .required)
                .field("remote_root", .string)
                .field("delete_paths", .array(of: .string), .required)
                .field("attempts", .int, .required)
                .field("next_attempt_at", .datetime, .required)
                .field("created_at", .datetime)
                .create()
            // Fluent exposes unique constraints but not ordinary scheduling indexes.
            try await sql.create(index: "replication_outbox_schedule_idx")
                .on("replication_outbox")
                .column("next_attempt_at")
                .column("created_at")
                .run()
            try await database.schema("firebase_document_mappings")
                .id()
                .field("kind", .string, .required)
                .field("entity_id", .uuid, .required)
                .field("document_id", .string, .required)
                .unique(on: "kind", "entity_id")
                .unique(on: "kind", "document_id")
                .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema("firebase_document_mappings").delete()
        try await database.schema("replication_outbox").delete()
        guard let sql = database as? any SQLDatabase else { throw Abort(.internalServerError) }
        try await sql.raw("DROP SEQUENCE replication_delivery_sequence").run()
    }
}
