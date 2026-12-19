import Fluent
import Vapor

/// Coalesces pending profile-picture updates for delivery to Clerk.
final class ClerkProfileUpdate: Model, @unchecked Sendable {
    static let schema = "clerk_profile_updates"
    @ID var id: UUID?
    @Field(key: "user_id") var userID: UUID
    @Field(key: "sync_image") var syncImage: Bool
    @Field(key: "attempts") var attempts: Int
    @Field(key: "next_attempt_at") var nextAttemptAt: Date

    init() {}
    init(userID: UUID, image: Bool) {
        self.userID = userID
        self.syncImage = image
        self.attempts = 0
        self.nextAttemptAt = .now
    }

    /// Schedules avatar delivery for a linked profile whose image changed.
    ///
    /// - Parameters:
    ///   - user: The saved profile with a nonempty Clerk link.
    ///   - image: Whether the image changed, with no work scheduled when false.
    ///   - db: The profile-save transaction holding its user-row lock.
    /// - Throws: A database or missing-ID error.
    /// - Note: Unlinked profiles schedule nothing. Existing pending work becomes eligible for immediate retry.
    static func enqueue(user: User, image: Bool, on db: any Database) async throws {
        guard image, let subject = user.clerkID, !subject.isEmpty else { return }
        let userID = try user.requireID()
        let pending = try await ClerkProfileUpdate.query(on: db)
            .filter(\ClerkProfileUpdate.$userID == userID).first()
            ?? ClerkProfileUpdate(userID: userID, image: true)
        pending.syncImage = pending.syncImage || image
        pending.attempts = 0
        pending.nextAttemptAt = .now
        try await pending.save(on: db)
    }
}
