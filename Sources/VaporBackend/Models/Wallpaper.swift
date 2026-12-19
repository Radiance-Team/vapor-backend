import Fluent
import Foundation

final class Wallpaper: Model, @unchecked Sendable {
    static let schema = "wallpapers"
    
    @ID
    var id: UUID?
    
    @OptionalField(key: "owner_id")
    var ownerID: UUID?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "last_update_date", on: .update)
    var lastUpdateDate: Date?

    @Field(key: "name")
    var name: String

    @Field(key: "image_url")
    var imageURL: URL

    @Field(key: "proxy_image_url")
    var proxyImageURL: URL

    @Siblings(through: WallpaperArtistPivot.self, from: \.$wallpaper, to: \.$artist)
    var artists: [User]

    @Field(key: "ai_use")
    var aiUse: String

    @Field(key: "tags")
    private(set) var storedTags: [String]

    @Field(key: "keywords")
    private(set) var storedKeywords: [String]

    @OptionalField(key: "tags_string")
    private(set) var tagsString: String?

    @OptionalField(key: "keywords_string")
    private(set) var keywordsString: String?

    var tags: [String] {
        get {
            StringBackedList.parse(tagsString, fallback: storedTags)
        }
        set {
            storedTags = newValue
            tagsString = StringBackedList.serialize(newValue)
        }
    }

    var keywords: [String] {
        get {
            StringBackedList.parse(keywordsString, fallback: storedKeywords)
        }
        set {
            storedKeywords = newValue
            keywordsString = StringBackedList.serialize(newValue)
        }
    }

    @OptionalField(key: "vision_tags_string")
    private(set) var visionTagsString: String?

    /// Search terms a vision model chose from the thumbnail.
    ///
    /// `nil` means the wallpaper is still waiting for tagging, while an empty array means it was
    /// tagged and no term applied.
    var visionTags: [String]? {
        get {
            visionTagsString.map { StringBackedList.parse($0) }
        }
        set {
            visionTagsString = newValue.map(StringBackedList.serialize)
        }
    }

    func keepImportedListsVerbatim() {
        tagsString = nil
        keywordsString = nil
    }
    
    @Siblings(through: WallpaperCollectionWallpaperPivot.self, from: \.$wallpaper, to: \.$wallpaperCollection)
    var collections: [WallpaperCollection]

    init() { }

    init(
        id: UUID? = nil,
        lastUpdateDate: Date? = nil,
        name: String,
        imageURL: URL,
        proxyImageURL: URL,
        aiUse: String,
        tags: [String],
        keywords: [String]
    ) {
        self.id = id
        self.lastUpdateDate = lastUpdateDate
        self.name = name
        self.imageURL = imageURL
        self.proxyImageURL = proxyImageURL
        self.aiUse = aiUse
        self.storedTags = tags
        self.storedKeywords = keywords
        self.tagsString = StringBackedList.serialize(tags)
        self.keywordsString = StringBackedList.serialize(keywords)
    }
    
    /// Builds a wallpaper response with credited artists and collection summaries.
    ///
    /// - Parameters:
    ///   - db: The database containing its artists and memberships.
    ///   - publicOnly: Whether to omit unapproved collection associations.
    /// - Returns: The wallpaper with public artist profiles and collection summaries without nested wallpapers.
    /// - Throws: A database or missing-ID error.
    /// - Important: `publicOnly` filters associations, not the wallpaper itself. Check wallpaper visibility separately.
    func toDTO(on db: any Database, publicOnly: Bool = false) async throws -> WallpaperDTOV1 {
        try await self.$collections.load(on: db)
        try await self.$artists.load(on: db)
        let artists = try await $artists.get(on: db).map({ $0.toPublicDTO() })
        let collections = try await $collections.get(on: db).filter { !publicOnly || $0.isApproved }.asyncMap({ try await $0.toDTONoWallpapers(for: db) })
        
        return .init(
            id: id,
            lastUpdateDate: lastUpdateDate,
            name: name,
            imageURL: imageURL,
            proxyImageURL: proxyImageURL,
            artists: artists,
            collections: collections,
            aiUse: aiUse,
            tags: tags,
            keywords: keywords,
            ownerID: ownerID,
            createdAt: createdAt
        )
    }
    
    /// Builds a wallpaper response suitable for embedding in a collection.
    ///
    /// - Parameter db: The database containing artist credit.
    /// - Returns: Wallpaper details with public artists and no collection graph.
    /// - Throws: A database error if artists cannot be loaded.
    func toDTONoCollections(on db: any Database) async throws -> WallpaperDTOV1 {
        try await self.$artists.load(on: db)
        let artists = try await $artists.get(on: db).map({ $0.toPublicDTO() })
        
        return .init(
            id: id,
            lastUpdateDate: lastUpdateDate,
            name: name,
            imageURL: imageURL,
            proxyImageURL: proxyImageURL,
            artists: artists,
            collections: nil,
            aiUse: aiUse,
            tags: tags,
            keywords: keywords,
            ownerID: ownerID,
            createdAt: createdAt
        )
    }
    
    /// Builds a wallpaper summary for profile credit listings.
    ///
    /// - Parameter db: The database containing artist credit.
    /// - Returns: Wallpaper image and metadata fields with public artists, without ownership or collection graphs.
    /// - Throws: A database error if artists cannot be loaded.
    func toSummaryDTO(on db: any Database) async throws -> WallpaperSummaryDTOV1 {
        try await self.$artists.load(on: db)
        let artists = try await $artists.get(on: db).map({ $0.toPublicDTO() })
        
        return .init(
            id: id,
            lastUpdateDate: lastUpdateDate,
            name: name,
            imageURL: imageURL,
            proxyImageURL: proxyImageURL,
            artists: artists,
            aiUse: aiUse,
            tags: tags,
            keywords: keywords,
            createdAt: createdAt
        )
    }
}
