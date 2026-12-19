import Vapor

/// The API representation of a OwnershipAssignment record.
struct OwnershipAssignmentDTOV1: Content {
    let id: UUID?
    let resourceKind: OwnershipResourceKind
    let resourceID: UUID
    let ownerID: UUID
    let actorID: UUID
    let reason: String
    let createdAt: Date
    let resourceName: String?
    let resourceImageURL: URL?
    let ownerName: String?
    let ownerImageURL: URL?
    let actorName: String?

    init(_ model: OwnershipAssignment, resourceName: String? = nil, resourceImageURL: URL? = nil,
         ownerName: String? = nil, ownerImageURL: URL? = nil, actorName: String? = nil) {
        self.id = model.id
        self.resourceKind = model.resourceKind
        self.resourceID = model.resourceID
        self.ownerID = model.ownerID
        self.actorID = model.actorID
        self.reason = model.reason
        self.createdAt = model.createdAt
        self.resourceName = resourceName
        self.resourceImageURL = resourceImageURL
        self.ownerName = ownerName
        self.ownerImageURL = ownerImageURL
        self.actorName = actorName
    }

}
