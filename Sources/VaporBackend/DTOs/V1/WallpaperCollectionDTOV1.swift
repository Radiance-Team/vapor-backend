import Fluent
import Vapor

struct WallpaperCollectionDTOV1: Content {
    let id: UUID?
    let lastUpdateDate: Date?
    let name: String
    let isExclusive: Bool
    let artists: [UserDTOV1]
    let aiUse: String?
    let tags: [String]?
    let wallpapers: [WallpaperDTOV1]?
    let isApproved: Bool?
    var ownerID: UUID? = nil
    var reviewState: CollectionReviewState? = nil
    /// Optional collection text, preserved when omitted or null in an update and cleared by an empty string.
    var description: String? = nil
    var createdAt: Date? = nil
    var collectionWallpaperSize: WallpaperCollectionSizeDTOV1? = nil

    /// Whether the collection can be announced, defaulting to true on creation and preserving the saved value when omitted or null.
    var shouldSendPublicationNotification: Bool? = nil

    /// Collection Advent metadata, kept when omitted and cleared when null.
    @OptionalUpdate var adventOfWallpaperDetails: AdventOfWallpaperDetailsDTOV1? = nil
    
    /// Creates an unsaved collection from its metadata fields.
    ///
    /// - Returns: A collection with default AI/tags/layout/Advent values for omitted fields.
    /// - Throws: HTTP 400 if the name is blank or the Advent metadata is invalid.
    /// - Important: This does not attach wallpapers or artists, assign ownership, or enforce publication rules.
    func toModel() throws -> WallpaperCollection {
        let model = WallpaperCollection(
            lastUpdateDate: lastUpdateDate,
            name: try CatalogName.validate(name),
            isExclusive: isExclusive,
            aiUse: aiUse ?? "none",
            tags: tags ?? [],
            isApproved: isApproved ?? false,
            collectionDescription: description,
            collectionWallpaperSize: collectionWallpaperSize?.toFields() ?? .init(),
            adventOfWallpaperDetails: try adventOfWallpaperDetails?.toModel() ?? .init()
        )

        model.shouldSendPublicationNotification = shouldSendPublicationNotification ?? true
        
        if let id {
            model.id = id
        }
            
        return model
    }
}

/// The layout size shared by wallpapers in a collection.
struct WallpaperCollectionSizeDTOV1: Content, Equatable {
    let width: Double
    let height: Double

    func toFields() -> WallpaperCollectionSize {
        .init(width: width, height: height)
    }
}
