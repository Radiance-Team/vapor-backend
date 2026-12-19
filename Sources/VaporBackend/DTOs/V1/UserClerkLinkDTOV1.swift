import Fluent
import Vapor

struct UserClerkLinkRequestDTOV1: Content {
    let clerkID: String
    let reason: String
}

struct UserClerkLinkResponseDTOV1: Content {
    let id: UUID
    let clerkID: String?

    init(_ user: User) throws {
        id = try user.requireID()
        clerkID = user.clerkID
    }
}

struct UserClerkLinkDTOV1: Content {
    let id: UUID?
    let userID: UUID
    let clerkID: String
    let actorID: UUID
    let mergedUserID: UUID?
    let reason: String
    let createdAt: Date

    init(_ link: UserClerkLink) {
        id = link.id
        userID = link.userID
        clerkID = link.clerkID
        actorID = link.actorID
        mergedUserID = link.mergedUserID
        reason = link.reason
        createdAt = link.createdAt
    }
}
