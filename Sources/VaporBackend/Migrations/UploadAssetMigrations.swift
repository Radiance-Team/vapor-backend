import Fluent

/// Upload storage migrations, registered through the model like other backend migrations.
extension UploadAsset: Migratable {
    static var migrations: [any Fluent.Migration] {
        Migration()
    }

    /// Creates the ownership registry without claiming historical image URLs.
    struct Migration: AsyncMigration {
        /// Preserves the identifier of the original standalone migration for existing databases.
        var name: String { "VaporBackend.CreateUploadAssets" }
        /// Creates upload records with unique provider identifiers.
        func prepare(on db: any Database) async throws {
            try await db.schema(UploadAsset.schema)
                .id()
                .field("owner_id", .uuid, .required)
                .field("provider_id", .string, .required)
                .unique(on: "provider_id")
                .field("state", .string, .required)
                .field("created_at", .datetime, .required)
                .field("upload_started_at", .datetime)
                .create()
        }
        /// Removes the registry without modifying provider images.
        func revert(on db: any Database) async throws {
            try await db.schema(UploadAsset.schema).delete()
        }
    }
}
