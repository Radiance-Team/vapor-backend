import Fluent

extension ImportRecord: Migratable {
    static var migrations: [any Fluent.Migration] { Migration() }

    struct Migration: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(ImportRecord.schema)
                .id()
                .field("namespace", .string, .required)
                .field("kind", .string, .required)
                .field("entity_id", .uuid, .required)
                .field("external_id", .string, .required)
                .unique(on: "namespace", "kind", "entity_id", name: "catalog_import_entity_uq")
                .unique(on: "namespace", "kind", "external_id", name: "catalog_import_external_uq")
                .create()
        }
        func revert(on database: any Database) async throws {
            try await database.schema(ImportRecord.schema).delete()
        }
    }
}
