import Fluent
import Vapor

struct WallpaperSummaryDTOV1: Content {
    let id: UUID?
    let lastUpdateDate: Date?
    let name: String
    let imageURL: URL
    let proxyImageURL: URL
    let artists: [UserDTOV1]
    let aiUse: String
    let tags: [String]
    let keywords: [String]
    var createdAt: Date? = nil
}
