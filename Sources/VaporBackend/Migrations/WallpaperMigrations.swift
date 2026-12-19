import Fluent
import Foundation

extension Wallpaper: Migratable {
    static var migrations: [any Migration] {
        CreateMigration()
        AddStringBackedLists()
        AddCreationDate()
        AddVisionTags()
    }
    
    struct CreateMigration: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(Wallpaper.schema)
                .id()
                .field("last_update_date", .date, .required)
                .field("name", .string, .required)
                .field("image_url", .string, .required)
                .field("proxy_image_url", .string, .required)
                .field("ai_use", .string, .required)
                .field("tags", .array(of: .string), .required)
                .field("keywords", .array(of: .string), .required)
                .create()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(Wallpaper.schema).delete()
        }
    }

    struct AddStringBackedLists: AsyncMigration {
        private final class WallpaperSnapshot: Model, @unchecked Sendable {
            static let schema = Wallpaper.schema

            @ID var id: UUID?
            @Field(key: "tags") var tags: [String]
            @Field(key: "keywords") var keywords: [String]
            @OptionalField(key: "tags_string") var tagsString: String?
            @OptionalField(key: "keywords_string") var keywordsString: String?

            init() {}
        }

        func prepare(on database: any Database) async throws {
            try await database.schema(Wallpaper.schema)
                .field("tags_string", .string)
                .field("keywords_string", .string)
                .update()

            let wallpapers = try await WallpaperSnapshot.query(on: database).all()
            for wallpaper in wallpapers {
                wallpaper.tagsString = StringBackedList.serialize(wallpaper.tags)
                wallpaper.keywordsString = StringBackedList.serialize(wallpaper.keywords)
                try await wallpaper.save(on: database)
            }
        }

        func revert(on database: any Database) async throws {
            try await database.schema(Wallpaper.schema)
                .deleteField("keywords_string")
                .deleteField("tags_string")
                .update()
        }
    }

    struct AddCreationDate: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(Wallpaper.schema)
                .field("created_at", .datetime)
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(Wallpaper.schema)
                .deleteField("created_at")
                .update()
        }
    }

    struct AddVisionTags: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(Wallpaper.schema)
                .field("vision_tags_string", .string)
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(Wallpaper.schema)
                .deleteField("vision_tags_string")
                .update()
        }
    }
}
