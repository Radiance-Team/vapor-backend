import Fluent

extension OwnershipAssignment: Migratable {
    static var migrations: [any Fluent.Migration] {
        Migration()
    }

    struct Migration: AsyncMigration {
        func prepare(on db: any Database) async throws {
            try await db.schema(schema)
                .id()
                .field("resource_kind", .string, .required)
                .field("resource_id", .uuid, .required)
                .field("owner_id", .uuid, .required)
                .field("actor_id", .uuid, .required)
                .field("reason", .string, .required)
                .field("created_at", .datetime, .required)
                .create()
        }
        func revert(on db: any Database) async throws {
            try await db.schema(schema).delete()
        }
    }
}
