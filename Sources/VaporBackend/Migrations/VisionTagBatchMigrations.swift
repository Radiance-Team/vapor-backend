import Fluent

extension VisionTagBatch: Migratable {
    static var migrations: [any Fluent.Migration] {
        Migration()
    }

    struct Migration: AsyncMigration {
        func prepare(on db: any Database) async throws {
            try await db.schema(VisionTagBatch.schema)
                .id()
                .field("name", .string, .required)
                .unique(on: "name")
                .field("requests", .json, .required)
                .field("created_at", .datetime, .required)
                .create()
        }

        func revert(on db: any Database) async throws {
            try await db.schema(VisionTagBatch.schema).delete()
        }
    }
}
