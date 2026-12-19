import Fluent
import Vapor

struct WallpaperDTOV1: Content {
    let id: UUID?
    let lastUpdateDate: Date?
    let name: String?
    let imageURL: URL?
    let proxyImageURL: URL?
    let artists: [UserDTOV1]?
    let collections: [WallpaperCollectionDTOV1]?
    let aiUse: String?
    let tags: [String]?
    let keywords: [String]?
    var ownerID: UUID? = nil
    var createdAt: Date? = nil
    
    /// Creates an unsaved wallpaper from required image and metadata fields.
    ///
    /// - Returns: A wallpaper using the supplied ID if present and defaults for any missing AI information, tags, or keywords.
    /// - Throws: HTTP 400 for a blank/missing name or missing image/thumbnail URL.
    /// - Important: This does not attach artists or collections, assign ownership, preserve creation dates,
    ///   or validate upload ownership. The caller performs those operations separately.
    func toModel() throws -> Wallpaper {
        let name = try CatalogName.validate(name)
        guard let imageURL, let proxyImageURL else {
            throw Abort(.badRequest, reason: "Both wallpaper image URLs are required")
        }
        
        let model = Wallpaper(
            lastUpdateDate: lastUpdateDate,
            name: name,
            imageURL: imageURL,
            proxyImageURL: proxyImageURL,
            aiUse: aiUse ?? "none",
            tags: tags ?? [],
            keywords: keywords ?? []
        )
        
        if let id {
            model.id = id
        }
            
        return model
    }
}
