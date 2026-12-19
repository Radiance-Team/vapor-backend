import Fluent

extension CollaborationGrant: Migratable {
    static var migrations: [any Fluent.Migration] {
        Migration()
    }

    struct Migration: AsyncMigration {
        func prepare(on db: any Database) async throws {
            try await db.schema(WallpaperCollection.schema)
                .field("owner_id", .uuid, .references(User.schema, "id", onDelete: .restrict))
                .update()
            try await db.schema(Wallpaper.schema)
                .field("owner_id", .uuid, .references(User.schema, "id", onDelete: .restrict))
                .update()
            try await db.schema(schema)
                .id()
                .field("owner_id", .uuid, .required, .references(User.schema, "id", onDelete: .cascade))
                .field("invitee_id", .uuid, .required, .references(User.schema, "id", onDelete: .cascade))
                .field("collection_id", .uuid, .required, .references(WallpaperCollection.schema, "id", onDelete: .cascade))
                .field("permissions", .array(of: .string), .required)
                .field("accepted_at", .datetime)
                .field("revoked_at", .datetime)
                .field("created_at", .datetime)
                .create()
        }
        func revert(on db: any Database) async throws {
            try await db.schema(schema).delete()
            try await db.schema(WallpaperCollection.schema)
                .deleteField("owner_id")
                .update()
            try await db.schema(Wallpaper.schema)
                .deleteField("owner_id")
                .update()
        }
    }
}
