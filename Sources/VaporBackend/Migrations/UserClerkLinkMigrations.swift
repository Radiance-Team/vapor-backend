import Fluent

extension UserClerkLink: Migratable {
    static var migrations: [any Fluent.Migration] {
        CreateMigration()
        AddMergedUserID()
    }

    struct CreateMigration: AsyncMigration {
        func prepare(on database: any Database) async throws {
            // No foreign keys: deleting an account must not remove its audit history.
            try await database.schema(schema)
                .id()
                .field("user_id", .uuid, .required)
                .field("clerk_id", .string, .required)
                .field("actor_id", .uuid, .required)
                .field("reason", .string, .required)
                .field("created_at", .datetime, .required)
                .create()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(schema).delete()
        }
    }

    struct AddMergedUserID: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(schema).field("merged_user_id", .uuid).update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(schema).deleteField("merged_user_id").update()
        }
    }
}
