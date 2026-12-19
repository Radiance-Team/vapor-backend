import Vapor

/// The API representation of a CollaborationGrant record.
struct CollaborationGrantDTOV1: Content {
    let id: UUID?
    let ownerID: UUID
    let inviteeID: UUID
    let collectionID: UUID
    let collectionName: String?
    let collectionCreatedAt: Date?
    let permissions: [CollaborationPermissionDTOV1]
    let acceptedAt: Date?
    let revokedAt: Date?
    let createdAt: Date?

    init(_ model: CollaborationGrant, collectionName: String? = nil, collectionCreatedAt: Date? = nil) {
        self.id = model.id
        self.ownerID = model.ownerID
        self.inviteeID = model.inviteeID
        self.collectionID = model.collectionID
        self.collectionName = collectionName
        self.collectionCreatedAt = collectionCreatedAt
        self.permissions = model.permissions.map(CollaborationPermissionDTOV1.init)
        self.acceptedAt = model.acceptedAt
        self.revokedAt = model.revokedAt
        self.createdAt = model.createdAt
    }

}
