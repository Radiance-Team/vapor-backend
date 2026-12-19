import Fluent
import Foundation

final class WallpaperCollection: Model, @unchecked Sendable {
    static let schema = "wallpaper_collections"
    
    @OptionalField(key: "review_state")
    var reviewState: CollectionReviewState?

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

    @OptionalField(key: "description")
    var collectionDescription: String?

    @Group(key: "collection_wallpaper_size")
    var collectionWallpaperSize: WallpaperCollectionSize

    @Group(key: "advent_of_wallpaper_details")
    var adventOfWallpaperDetails: AdventOfWallpaperDetails

    @Field(key: "is_exclusive")
    var isExclusive: Bool

    @Field(key: "is_approved")
    var isApproved: Bool

    /// Whether publication may claim an announcement. False also suppresses future publications.
    @Field(key: "should_send_publication_notification")
    var shouldSendPublicationNotification: Bool

    /// Finds the distinct artists credited across this collection's wallpapers.
    ///
    /// - Parameter db: The database containing memberships and artist credit.
    /// - Returns: Each credited profile once, without a guaranteed artist display order.
    /// - Throws: A database or missing-ID error.
    func artists(on db: any Database) async throws -> [User] {
        try await self.$wallpapers.load(on: db)
        let wallpapers = try await $wallpapers.get(on: db)
        let artists = try await wallpapers.asyncMap { wallpaper in
            try await wallpaper.$artists.load(on: db)
            return try await wallpaper.$artists.get(on: db)
        }
        let flattenedArtists: [User] = artists.flatMap({ $0 })
        
        var setArtists: [User] = []
        
        for artist in flattenedArtists where try !setArtists.contains(where: { try $0.requireID() == artist.requireID() }) {
            setArtists.append(artist)
        }
        
        return setArtists
    }

    @Field(key: "ai_use")
    var aiUse: String

    @Field(key: "tags")
    var storedTags: [String]

    @OptionalField(key: "tags_string")
    var tagsString: String?

    var tags: [String] {
        get {
            StringBackedList.parse(tagsString, fallback: storedTags)
        }
        set {
            storedTags = newValue
            tagsString = StringBackedList.serialize(newValue)
        }
    }
    
    @Siblings(through: WallpaperCollectionWallpaperPivot.self, from: \.$wallpaperCollection, to: \.$wallpaper)
    var wallpapers: [Wallpaper]

    /// Retrieves this collection's wallpapers in stable display order.
    ///
    /// - Parameter db: The database containing its memberships.
    /// - Returns: Memberships ordered by position, then wallpaper UUID, with wallpapers and artists loaded.
    /// - Throws: A database or missing-ID error.
    func orderedWallpaperMemberships(on db: any Database) async throws -> [WallpaperCollectionWallpaperPivot] {
        try await WallpaperCollectionWallpaperPivot.query(on: db)
            .filter(\.$wallpaperCollection.$id == requireID())
            .sort(\.$order).sort(\.$wallpaper.$id)
            .with(\.$wallpaper) { $0.with(\.$artists) }
            .all()
    }

    /// Adds a wallpaper at the end of this collection's display order.
    ///
    /// - Parameters:
    ///   - wallpaper: The persisted wallpaper to attach.
    ///   - db: The mutation transaction holding this collection's row lock.
    /// - Throws: A database or missing-ID error.
    /// - Important: The caller must check ownership, artist consent, and whether membership
    ///   already exists. This does not withdraw publication or record moderation history.
    func appendWallpaper(_ wallpaper: Wallpaper, on db: any Database) async throws {
        let lastOrder = try await WallpaperCollectionWallpaperPivot.query(on: db)
            .filter(\.$wallpaperCollection.$id == requireID()).max(\.$order)
        try await WallpaperCollectionWallpaperPivot(
            wallpaper: wallpaper, wallpaperCollection: self, order: (lastOrder ?? -1) + 1
        ).create(on: db)
    }

    init() { }

    init(
        id: UUID? = nil, lastUpdateDate: Date? = nil, name: String, isExclusive: Bool,
        aiUse: String, tags: [String], isApproved: Bool = false, collectionDescription: String? = nil,
        collectionWallpaperSize: WallpaperCollectionSize = .init(),
        adventOfWallpaperDetails: AdventOfWallpaperDetails = .init()
    ) {
        self.id = id
        self.lastUpdateDate = lastUpdateDate
        self.name = name
        self.collectionDescription = collectionDescription
        self.collectionWallpaperSize = collectionWallpaperSize
        self.adventOfWallpaperDetails = adventOfWallpaperDetails
        self.isExclusive = isExclusive
        self.aiUse = aiUse
        self.storedTags = tags
        self.tagsString = StringBackedList.serialize(tags)
        self.isApproved = isApproved
        self.shouldSendPublicationNotification = true
    }
    
    /// Builds the complete collection response.
    ///
    /// - Parameter db: The database containing its ordered wallpapers and artist credit.
    /// - Returns: Collection metadata, distinct public artist profiles, and ordered wallpapers without nested collections.
    /// - Throws: A database or missing-ID error.
    /// - Note: This does not check whether the collection is publicly visible.
    func toDTO(for db: any Database) async throws -> WallpaperCollectionDTOV1 {
        let wallpapers = try await orderedWallpaperMemberships(on: db)
            .asyncMap { try await $0.wallpaper.toDTONoCollections(on: db) }
        let artists = try await self.artists(on: db).map({ $0.toPublicDTO() })

        return .init(
            id: id,
            lastUpdateDate: lastUpdateDate,
            name: name,
            isExclusive: isExclusive,
            artists: artists,
            aiUse: aiUse,
            tags: tags,
            wallpapers: wallpapers,
            isApproved: isApproved,
            ownerID: ownerID,
            reviewState: reviewState ?? (isApproved ? .approved : .pending),
            description: collectionDescription,
            createdAt: createdAt,
            collectionWallpaperSize: collectionWallpaperSize.toDTO(),
            shouldSendPublicationNotification: shouldSendPublicationNotification,
            adventOfWallpaperDetails: adventOfWallpaperDetails.toDTO()
        )
    }
    
    /// Builds a collection summary without its wallpaper graph.
    ///
    /// - Parameter db: The database used to resolve the collection's artist credit.
    /// - Returns: Collection metadata and distinct public artists, with `wallpapers` omitted.
    /// - Throws: A database or missing-ID error.
    func toDTONoWallpapers(for db: any Database) async throws -> WallpaperCollectionDTOV1 {
        let artists = try await self.artists(on: db).map({ $0.toPublicDTO() })
        
        return toDTONoWallpapers(artists: artists)
    }

    /// Builds a collection summary from artist profiles supplied by the caller.
    ///
    /// - Parameter artists: The already-loaded distinct artist profiles for the entire collection.
    /// - Returns: Collection metadata and those artists, with `wallpapers` omitted.
    /// - Important: This does not load or validate artist credit. Supply the complete collection artist list.
    func toDTONoWallpapers(artists: [UserDTOV1]) -> WallpaperCollectionDTOV1 {
        return .init(
            id: id,
            lastUpdateDate: lastUpdateDate,
            name: name,
            isExclusive: isExclusive,
            artists: artists,
            aiUse: aiUse,
            tags: tags,
            wallpapers: nil,
            isApproved: isApproved,
            ownerID: ownerID,
            reviewState: reviewState ?? (isApproved ? .approved : .pending),
            description: collectionDescription,
            createdAt: createdAt,
            collectionWallpaperSize: collectionWallpaperSize.toDTO(),
            shouldSendPublicationNotification: shouldSendPublicationNotification,
            adventOfWallpaperDetails: adventOfWallpaperDetails.toDTO()
        )
    }
}

/// Publication review states, encoded using the existing API and database strings.
enum CollectionReviewState: String, Codable, Sendable {
    case draft, pending, approved, rejected
}
