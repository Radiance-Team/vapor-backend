import Fluent
import FluentSQL
import Foundation

extension WallpaperCollection: Migratable {
    static var migrations: [any Migration] {
        CreateMigration()
        AddStringBackedLists()
        AddIsApproved()
        AddDescription()
        AddCreationDate()
        AddCollectionWallpaperSize()
        AddAdventOfWallpaperDetails()
        AddPublicationNotification()
    }

    struct AddPublicationNotification: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .field("should_send_publication_notification", .bool, .required, .sql(.default(false)))
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .deleteField("should_send_publication_notification")
                .update()
        }
    }
    
    struct AddAdventOfWallpaperDetails: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .field("advent_of_wallpaper_details_year", .int)
                .field("advent_of_wallpaper_details_day", .int)
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .deleteField("advent_of_wallpaper_details_day")
                .deleteField("advent_of_wallpaper_details_year")
                .update()
        }
    }

    struct AddCollectionWallpaperSize: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .field("collection_wallpaper_size_width", .double)
                .field("collection_wallpaper_size_height", .double)
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .deleteField("collection_wallpaper_size_width")
                .deleteField("collection_wallpaper_size_height")
                .update()
        }
    }

    struct AddDescription: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .field("description", .string)
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .deleteField("description")
                .update()
        }
    }

    struct CreateMigration: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .id()
                .field("last_update_date", .date, .required)
                .field("name", .string, .required)
                .field("is_exclusive", .bool, .required)
                .field("ai_use", .string, .required)
                .field("tags", .array(of: .string), .required)
                .create()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema).delete()
        }
    }

    struct AddStringBackedLists: AsyncMigration {
        // Query only columns present at this point in migration history.
        private final class CollectionSnapshot: Model, @unchecked Sendable {
            static let schema = WallpaperCollection.schema

            @ID var id: UUID?
            @Field(key: "tags") var tags: [String]
            @OptionalField(key: "tags_string") var tagsString: String?

            init() {}
        }

        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .field("tags_string", .string)
                .update()

            let collections = try await CollectionSnapshot.query(on: database).all()
            for collection in collections {
                collection.tagsString = StringBackedList.serialize(collection.tags)
                try await collection.save(on: database)
            }
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .deleteField("tags_string")
                .update()
        }
    }

    struct AddIsApproved: AsyncMigration {
        private final class ApprovalSnapshot: Model, @unchecked Sendable {
            static let schema = WallpaperCollection.schema

            @ID var id: UUID?
            @OptionalField(key: "is_approved") var isApproved: Bool?

            init() {}
        }

        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .field("is_approved", .bool)
                .update()

            try await ApprovalSnapshot.query(on: database)
                .set(\.$isApproved, to: true)
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .deleteField("is_approved")
                .update()
        }
    }

    struct AddCreationDate: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .field("created_at", .datetime)
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(WallpaperCollection.schema)
                .deleteField("created_at")
                .update()
        }
    }
}
