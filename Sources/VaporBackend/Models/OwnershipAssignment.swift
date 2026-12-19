import Fluent
import Vapor

enum OwnershipResourceKind: String, Codable, Sendable {
    case collection, wallpaper
}

final class OwnershipAssignment: Model, @unchecked Sendable {
    static let schema = "ownership_assignments"
    @ID
    var id: UUID?
    @Field(key: "resource_kind")
    var resourceKind: OwnershipResourceKind
    @Field(key: "resource_id")
    var resourceID: UUID
    @Field(key: "owner_id")
    var ownerID: UUID
    @Field(key: "actor_id")
    var actorID: UUID
    @Field(key: "reason")
    var reason: String
    @Field(key: "created_at")
    var createdAt: Date
    init() {}
    init(kind: OwnershipResourceKind, resourceID: UUID, ownerID: UUID, actorID: UUID, reason: String) {
        self.resourceKind = kind
        self.resourceID = resourceID
        self.ownerID = ownerID
        self.actorID = actorID
        self.reason = reason
        self.createdAt = .now
    }
}
