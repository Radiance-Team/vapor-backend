import Fluent
import FluentSQL

extension ClerkProfileUpdate: Migratable {
    static var migrations: [any Migration] {
        CreateMigration()
        RemoveNameUpdates()
    }

    struct CreateMigration: AsyncMigration {
        func prepare(on db: any Database) async throws {
            try await db.schema(ClerkProfileUpdate.schema)
                .id()
                .field("user_id", .uuid, .required, .references(User.schema, "id", onDelete: .cascade))
                .unique(on: "user_id")
                .field("sync_name", .bool, .required)
                .field("sync_image", .bool, .required)
                .field("attempts", .int, .required)
                .field("next_attempt_at", .datetime, .required)
                .create()
        }
        func revert(on db: any Database) async throws {
            try await db.schema(ClerkProfileUpdate.schema).delete()
        }
    }

    struct RemoveNameUpdates: AsyncMigration {
        func prepare(on db: any Database) async throws {
            try await ClerkProfileUpdate.query(on: db)
                .filter(\.$syncImage == false)
                .delete()
            try await db.schema(ClerkProfileUpdate.schema)
                .deleteField("sync_name")
                .update()
        }

        func revert(on db: any Database) async throws {
            try await db.schema(ClerkProfileUpdate.schema)
                .field("sync_name", .bool, .required, .sql(.default(false)))
                .update()
        }
    }

}
