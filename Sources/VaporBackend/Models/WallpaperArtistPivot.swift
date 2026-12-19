import Fluent
import Foundation

final class WallpaperArtistPivot: Model, @unchecked Sendable {
    static let schema = "wallpapers+artists"
    
    @ID
    var id: UUID?
    
    @Parent(key: "artist_id")
    var artist: User

    @Parent(key: "wallpaper_id")
    var wallpaper: Wallpaper
    
    init() {}
    
    init(id: UUID? = nil, artist: User, wallpaper: Wallpaper) {
        self.id = id
        self.artist = artist
        self.wallpaper = wallpaper
    }
}
