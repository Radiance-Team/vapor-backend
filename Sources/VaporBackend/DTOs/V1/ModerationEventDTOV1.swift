import Vapor

/// The API representation of a ModerationEvent record.
struct ModerationEventDTOV1: Content {
    let id: UUID?
    let collectionID: UUID
    let actorID: UUID
    let action: ModerationEvent.Action
    let reason: String?
    let createdAt: Date

    init(_ model: ModerationEvent) {
        self.id = model.id
        self.collectionID = model.collectionID
        self.actorID = model.actorID
        self.action = model.action
        self.reason = model.reason
        self.createdAt = model.createdAt
    }

}
