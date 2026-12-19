import Vapor

/// The complete, unique current membership IDs in their desired display order.
struct WallpaperOrderDTOV1: Content {
    let wallpaperIDs: [UUID]
}
