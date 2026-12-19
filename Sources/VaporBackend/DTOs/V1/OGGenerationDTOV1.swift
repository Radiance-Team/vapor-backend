import Vapor

/// A collection’s wallpaper IDs and optional preview formats.
struct GenerateOGRequestV1: Content {
    let collectionId: String
    let wallpaperIds: [String]
    let formats: [String]?
}

/// The number of preview jobs accepted for in-memory processing, not completed renders.
struct GenerateOGResponseV1: Content {
    let queued: Int
}
