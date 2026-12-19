import Fluent

extension User.AccessKey: Migratable {
    static var migrations: [any Migration] {
        CreateMigration()
    }
    
    struct CreateMigration: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(User.AccessKey.schema)
                .field("id", .string, .required)
                .field("name", .string, .required)
                .field("user_id", .uuid, .required, .references(User.schema, "id", onDelete: .cascade))
                .field("key_hash", .string, .required)
                .field("display_prefix", .string, .required)
                .unique(on: "key_hash")
                .unique(on: .id)
                .create()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(User.AccessKey.schema).delete()
        }
    }
}
