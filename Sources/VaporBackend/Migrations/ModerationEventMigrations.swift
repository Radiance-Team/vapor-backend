import Fluent
import SQLKit
import Vapor

/// Registers the existing catalog review migrations through their moderation model.
///
/// - Important: Register after the wallpaper and collection migrations. The timestamp
///   migration updates both tables. Keep the historical migration names and order.
extension ModerationEvent: Migratable {
    static var migrations: [any Migration] {
        AddCatalogOperations()
        PreserveCatalogTimestampPrecision()
    }

    /// Adds review state and moderation history while preserving existing approvals.
    struct AddCatalogOperations: AsyncMigration {
        /// Retains the standalone migration identifier for databases that already applied it.
        var name: String { "VaporBackend.AddCatalogOperations" }

        /// Adds collection review state and creates moderation history.
        func prepare(on db: any Database) async throws {
            try await db.schema(WallpaperCollection.schema)
                .field("review_state", .string)
                .update()
            try await db.schema(ModerationEvent.schema)
                .id()
                .field("collection_id", .uuid, .required)
                .field("actor_id", .uuid, .required)
                .field("action", .string, .required)
                .field("reason", .string)
                .field("created_at", .datetime, .required)
                .create()
        }
        /// Removes moderation history and the added review-state field.
        func revert(on db: any Database) async throws {
            try await db.schema(ModerationEvent.schema).delete()
            try await db.schema(WallpaperCollection.schema).deleteField("review_state").update()
        }
    }

    /// Retains update times below day precision for catalog change detection.
    struct PreserveCatalogTimestampPrecision: AsyncMigration {
        /// Retains the standalone migration identifier so timestamp conversion is not repeated.
        var name: String { "VaporBackend.PreserveCatalogTimestampPrecision" }

        /// Preserves fractional catalog update times.
        func prepare(on db: any Database) async throws {
            try await updateTimestampFields(to: .datetime, on: db)
        }

        /// Restores the historical date-only catalog fields.
        func revert(on db: any Database) async throws {
            try await updateTimestampFields(to: .date, on: db)
        }

        /// Converts both catalog timestamps using UTC rather than the connection timezone.
        private func updateTimestampFields(to type: DatabaseSchema.DataType, on database: any Database) async throws {
            try await database.transaction { db in
                guard let sql = db as? any SQLDatabase else {
                    throw Abort(.internalServerError)
                }
                // Fluent handles the schema changes. PostgreSQL's implicit date/timestamp
                // conversion uses the connection timezone, so scope it to UTC for this transaction.
                try await sql.raw("SET LOCAL TIME ZONE 'UTC'").run()
                for schema in [Wallpaper.schema, WallpaperCollection.schema] {
                    try await db.schema(schema)
                        .updateField("last_update_date", type)
                        .update()
                }
            }
        }
    }
}
