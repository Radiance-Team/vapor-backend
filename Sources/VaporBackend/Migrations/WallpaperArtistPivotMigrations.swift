import Fluent

extension WallpaperArtistPivot: Migratable {
    static var migrations: [any Migration] {
        CreateMigration()
    }
    
    struct CreateMigration: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperArtistPivot.schema)
                .id()
                .field("artist_id", .uuid, .required, .references(User.schema, "id", onDelete: .cascade))
                .field("wallpaper_id", .uuid, .required, .references(Wallpaper.schema, "id", onDelete: .cascade))
                .unique(on: "artist_id", "wallpaper_id")
                .create()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperArtistPivot.schema).delete()
        }
    }
}
