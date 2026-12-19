import Vapor

/// Typed query parameters for the public collection index. Pagination is decoded by Fluent.
struct WallpaperCollectionQueryDTOV1: Content {
    var tag: String?
    var artistName: String?
    let adventYear: Int?
    let sort: Sort?

    enum Sort: String, Codable, Hashable, Sendable {
        case createdAt, lastUpdateDate
    }

    mutating func afterDecode() throws {
        tag = try Self.normalized(tag, key: "tag")
        artistName = try Self.normalized(artistName, key: "artistName")
        if let adventYear, adventYear <= 0 {
            throw Abort(.badRequest, reason: "adventYear must be a positive integer")
        }
    }

    private static func normalized(_ value: String?, key: String) throws -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Abort(.badRequest, reason: "\(key) must not be empty") }
        return trimmed
    }
}
