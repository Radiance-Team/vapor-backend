import Fluent
import Vapor

/// Records collection changes and review decisions with their audit actor.
final class ModerationEvent: Model, @unchecked Sendable {
    /// Actions retained in a collection's moderation history.
    enum Action: String, Codable, Sendable {
        case submitted, edited, deleted, approved, rejected, resubmitted
        case wallpaperLinked = "wallpaper_linked"
        case wallpaperUnlinked = "wallpaper_unlinked"
        case wallpaperEdited = "wallpaper_edited"
        case creditWithdrawn = "credit_withdrawn"
    }

    static let schema = "moderation_events"

    @ID
    var id: UUID?

    @Field(key: "collection_id")
    var collectionID: UUID

    @Field(key: "actor_id")
    var actorID: UUID

    @Field(key: "action")
    var action: Action

    @OptionalField(key: "reason")
    var reason: String?

    @Field(key: "created_at")
    var createdAt: Date

    /// Creates an empty model for Fluent decoding.
    init() {}

    /// Creates an unsaved history event at the current time.
    ///
    /// - Parameters:
    ///   - collectionID: The collection whose history includes this action.
    ///   - actorID: The caller-supplied audit account, which may be an owner, artist, or moderator.
    ///   - action: The catalog change or review decision to record.
    ///   - reason: An optional explanation retained in the history.
    /// - Important: HTTP callers preserve the original administrator as the audit actor during impersonation.
    init(collectionID: UUID, actorID: UUID, action: Action, reason: String? = nil) {
        self.collectionID = collectionID
        self.actorID = actorID
        self.action = action
        self.reason = reason
        self.createdAt = .now
    }
}
