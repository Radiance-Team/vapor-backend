import Fluent
import Vapor

/// Import receipts survive catalog deletion so replay cannot silently restore removed records.
/// Namespaces are opaque operator-supplied identifiers, never deployment addresses.
final class ImportRecord: Model, @unchecked Sendable {
    enum Kind: String, Codable, Sendable { case collection, wallpaper, user }
    static let schema = "catalog_import_records"
    @ID var id: UUID?
    @Field(key: "namespace") var namespace: String
    @Field(key: "kind") var kind: Kind
    @Field(key: "entity_id") var entityID: UUID
    @Field(key: "external_id") var externalID: String

    init() {}
    init(namespace: String, kind: Kind, entityID: UUID, externalID: String) {
        self.namespace = namespace
        self.kind = kind
        self.entityID = entityID
        self.externalID = externalID
    }

    /// Records a stable external reference for a historical import.
    ///
    /// - Parameters:
    ///   - kind: The kind of imported entity.
    ///   - id: Its stable backend UUID.
    ///   - namespace: The source namespace already validated by the caller.
    ///   - externalID: Its nonempty source ID, at most 1,024 UTF-8 bytes without control characters.
    ///   - exists: Whether the locked canonical entity currently exists.
    ///   - db: The entity's import transaction.
    /// - Throws: HTTP 400 for an invalid source ID, or HTTP 409 for conflicting receipts or replay
    ///   of an entity previously imported and then deleted.
    /// - Important: The caller must also compare existing metadata and relationships in this
    ///   transaction. A valid receipt alone does not make an import compatible.
    static func record(_ kind: Kind, id: UUID, namespace: String, externalID: String,
                       exists: Bool, on db: any Database) async throws {
        guard !externalID.isEmpty, externalID.utf8.count <= 1024,
              externalID.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Abort(.badRequest, reason: "Invalid external reference")
        }
        let receipts = try await query(on: db).filter(\.$kind == kind).filter(\.$entityID == id).all()
        guard exists || receipts.isEmpty else {
            throw Abort(.conflict, reason: "Previously imported record was removed; replay will not restore it")
        }
        if let receipt = receipts.first(where: { $0.namespace == namespace }) {
            guard receipt.externalID == externalID else { throw Abort(.conflict, reason: "Import reference differs") }
            return
        }
        guard try await query(on: db).filter(\.$namespace == namespace).filter(\.$kind == kind)
            .filter(\.$externalID == externalID).first() == nil else {
            throw Abort(.conflict, reason: "External reference is mapped to another backend UUID")
        }
        // Exact metadata or verified identity checks in the handler must also pass.
        // Any conflict rolls back this receipt together with the catalog changes.
        try await ImportRecord(namespace: namespace, kind: kind, entityID: id, externalID: externalID).create(on: db)
    }

    /// Checks whether a source namespace can be used for import receipts.
    ///
    /// - Parameter value: The operator-supplied namespace.
    /// - Returns: `true` for 1–128 UTF-8 bytes using ASCII letters, digits, `_`, `-`, `:`, or `.`.
    /// - Note: Namespaces identify sources. They are not destination projects or URLs.
    static func validNamespace(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128
            && value.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-:.").contains($0) }
    }
}
