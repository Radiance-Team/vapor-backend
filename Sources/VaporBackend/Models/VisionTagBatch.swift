import Fluent
import Foundation

final class VisionTagBatch: Model, @unchecked Sendable {
    static let schema = "vision_tag_batches"

    struct Entry: Codable, Sendable {
        let wallpaperID: UUID
        let imageURL: String
    }

    @ID
    var id: UUID?

    @Field(key: "name")
    var name: String

    /// The entries are stored as a single JSON object because Fluent treats a bare array of objects as a Postgres array.
    @Field(key: "requests")
    private var storedRequests: StoredRequests

    var requests: [Entry] { storedRequests.entries }

    struct StoredRequests: Codable, Sendable {
        let entries: [Entry]
    }

    @Field(key: "created_at")
    var createdAt: Date

    init() {}

    init(name: String, requests: [Entry]) {
        self.id = UUID()
        self.name = name
        self.storedRequests = StoredRequests(entries: requests)
        self.createdAt = .now
    }
}
