import Fluent
import Vapor

/// Scoped permissions for one collection.
///
/// - Important: Only an accepted credit permission grants artist attribution
///   consent. Edit and submit permissions do not imply consent.
final class CollaborationGrant: Model, @unchecked Sendable {
    static let schema = "collaboration_grants"
    @ID
    var id: UUID?
    @Field(key: "owner_id")
    var ownerID: UUID
    @Field(key: "invitee_id")
    var inviteeID: UUID
    @Field(key: "collection_id")
    var collectionID: UUID
    @Field(key: "permissions")
    var permissions: [Permission]
    @OptionalField(key: "accepted_at")
    var acceptedAt: Date?
    @OptionalField(key: "revoked_at")
    var revokedAt: Date?
    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    enum Permission: String, Codable, Sendable {
        case edit, submit, credit
    }
    init() {}
    init(ownerID: UUID, inviteeID: UUID, collectionID: UUID, permissions: [Permission]) {
        self.ownerID = ownerID
        self.inviteeID = inviteeID
        self.collectionID = collectionID
        self.permissions = permissions
    }
}
