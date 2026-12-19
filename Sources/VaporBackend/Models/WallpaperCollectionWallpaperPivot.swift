import Fluent
import Foundation

final class WallpaperCollectionWallpaperPivot: Model, @unchecked Sendable {
    static let schema = "wallpaper_collections+wallpapers"
    
    @ID
    var id: UUID?
    
    @Parent(key: "wallpaper_id")
    var wallpaper: Wallpaper

    @Parent(key: "collection_id")
    var wallpaperCollection: WallpaperCollection

    /// Zero-based position within this collection, independent of other memberships.
    @Field(key: "order")
    var order: Int
    
    init() {}
    
    init(id: UUID? = nil, wallpaper: Wallpaper, wallpaperCollection: WallpaperCollection, order: Int = 0) throws {
        self.id = id
        self.$wallpaper.id = try wallpaper.requireID()
        self.$wallpaperCollection.id = try wallpaperCollection.requireID()
        self.order = order
    }
}
