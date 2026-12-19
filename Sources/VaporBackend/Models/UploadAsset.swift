import Fluent
import Vapor

/// An image registered to one backend profile, independently of catalog references.
final class UploadAsset: Model, @unchecked Sendable {
    /// The persisted lifecycle of an owned provider image.
    enum State: String, Codable, Sendable {
        /// A registered upload that has not confirmed successful completion.
        case uploading
        /// A completed owned upload eligible for new image references.
        case ready
        /// Cleanup has begun and may need retrying, so new references are forbidden.
        case deleting
        /// Provider cleanup has completed or confirmed that the image is already absent.
        case deleted
    }

    static let schema = "upload_assets"

    @ID
    var id: UUID?

    @Field(key: "owner_id")
    var ownerID: UUID

    @Field(key: "provider_id")
    var providerID: String

    @Field(key: "state")
    var state: State

    @OptionalField(key: "upload_started_at")
    var uploadStartedAt: Date?

    @Field(key: "created_at")
    var createdAt: Date

    /// Creates an empty model for Fluent decoding.
    init() {}

    /// Creates an unsaved upload registration with a new provider ID.
    ///
    /// - Parameter ownerID: The persisted backend profile that will own the image.
    /// - Note: The new asset starts in `uploading`. This does not save a record or contact storage.
    init(ownerID: UUID) {
        self.id = UUID()
        self.ownerID = ownerID
        // Cloudflare reserves UUID-shaped IDs for its own generated identifiers.
        self.providerID = "upload-" + UUID().uuidString.lowercased()
        self.state = .uploading
        self.createdAt = .now
    }
}

