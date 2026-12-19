import Fluent
import Vapor

/// Permanent administrative audit, retained even after either account is deleted.
final class UserClerkLink: Model, @unchecked Sendable {
    static let schema = "user_clerk_links"

    @ID var id: UUID?
    @Field(key: "user_id") var userID: UUID
    @Field(key: "clerk_id") var clerkID: String
    @Field(key: "actor_id") var actorID: UUID
    @OptionalField(key: "merged_user_id") var mergedUserID: UUID?
    @Field(key: "reason") var reason: String
    @Field(key: "created_at") var createdAt: Date

    init() {}

    init(userID: UUID, clerkID: String, actorID: UUID, reason: String, mergedUserID: UUID? = nil) {
        self.userID = userID
        self.clerkID = clerkID
        self.actorID = actorID
        self.mergedUserID = mergedUserID
        self.reason = reason
        self.createdAt = .now
    }
}
