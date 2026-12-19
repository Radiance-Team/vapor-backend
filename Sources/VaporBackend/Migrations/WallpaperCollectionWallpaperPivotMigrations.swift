import Fluent
import FluentSQL

extension WallpaperCollectionWallpaperPivot: Migratable {
    static var migrations: [any Migration] {
        CreateMigration()
        AddOrder()
    }

    struct AddOrder: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollectionWallpaperPivot.schema)
                .field("order", .int, .required, .sql(.default(0)))
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollectionWallpaperPivot.schema)
                .deleteField("order")
                .update()
        }
    }
    
    struct CreateMigration: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollectionWallpaperPivot.schema)
                .id()
                .field("collection_id", .uuid, .required, .references(WallpaperCollection.schema, "id", onDelete: .cascade))
                .field("wallpaper_id", .uuid, .required, .references(Wallpaper.schema, "id", onDelete: .cascade))
                .unique(on: "collection_id", "wallpaper_id")
                .create()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollectionWallpaperPivot.schema).delete()
        }
    }
}
