import Fluent
import Foundation

/// Canonical entity namespaces stored as their existing string values in replication records.
enum ReplicationEntityKind: String, Codable, Sendable {
    case collection
    case wallpaper
    case user
}

/// Durable invalidations, deliberately without foreign keys: deletes must survive their source rows.
final class ReplicationOutbox: Model, @unchecked Sendable {
    /// Durable work performed for a canonical entity.
    enum Operation: String, Codable, Sendable {
        case update, delete, unpublish
    }

    static let schema = "replication_outbox"
    @ID var id: UUID?
    @Field(key: "kind") var kind: ReplicationEntityKind
    @Field(key: "entity_id") var entityID: UUID
    @Field(key: "operation") var operation: Operation
    @OptionalField(key: "remote_root") var remoteRoot: String?
    @Field(key: "delete_paths") var deletePaths: [String]
    @OptionalField(key: "blocked_reason") var blockedReason: String?
    @Field(key: "attempts") var attempts: Int
    @Field(key: "next_attempt_at") var nextAttemptAt: Date
    @Timestamp(key: "created_at", on: .create) var createdAt: Date?
    /// Creates an empty model for Fluent decoding.
    init() {}
    /// Creates an immediately eligible event with no previous failures.
    ///
    /// - Parameters:
    ///   - kind: The canonical entity kind.
    ///   - entityID: The source UUID, retained even after source deletion.
    ///   - operation: `update`, explicit `delete`, or publication `unpublish`.
    ///   - remoteRoot: The captured projection root required for deletion.
    ///   - deletePaths: Exact paths authorized by deletion or publication withdrawal.
    /// - Important: Update events store identity rather than snapshots so the worker reads the current canonical data.
    init(kind: ReplicationEntityKind, entityID: UUID, operation: Operation = .update, remoteRoot: String? = nil, deletePaths: [String] = []) {
        self.kind = kind
        self.entityID = entityID
        self.operation = operation
        self.remoteRoot = remoteRoot
        self.deletePaths = deletePaths
        self.attempts = 0
        self.nextAttemptAt = .now
    }
}

/// An exact legacy document ID supplied by import tooling.
///
/// - Important: Never infer identity from artist names.
final class FirebaseDocumentMapping: Model, @unchecked Sendable {
    static let schema = "firebase_document_mappings"
    @ID var id: UUID?
    @Field(key: "kind") var kind: ReplicationEntityKind
    @Field(key: "entity_id") var entityID: UUID
    @Field(key: "document_id") var documentID: String
    /// Creates an empty model for Fluent decoding.
    init() {}
    /// Associates a canonical entity with an explicitly verified legacy Firebase document ID.
    ///
    /// - Important: Mappings are unique by kind/entity and kind/document. Changing a mapping requires a plan for its former remote paths.
    init(kind: ReplicationEntityKind, entityID: UUID, documentID: String) {
        self.kind = kind
        self.entityID = entityID
        self.documentID = documentID
    }
}
