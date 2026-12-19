import Fluent
import Vapor

/// Immutable projections of public database fields. No Fluent property wrappers or account secrets.
struct PublicUserRecord: Sendable {
    let id: UUID
    let name: String
    let imageURL: URL
    let color: String
    let order: Int?
    let primaryRole: Role?
    let roles: [Role]
    let longDescription: String?
    let shortDescription: String?
    let socials: SocialsDTOV1
    let isVerifiedArtist: Bool

    init(_ user: User) throws {
        id = try user.requireID()
        name = user.name
        imageURL = user.imageURL
        color = user.color
        order = user.order
        primaryRole = user.primaryRole
        roles = user.roles
        longDescription = user.longDescription
        shortDescription = user.shortDescription
        socials = user.socials.toDTO()
        isVerifiedArtist = user.isVerifiedArtist
    }

    /// Select only the public columns needed by the projection, including grouped social fields.
    static func query(on db: any Database) -> QueryBuilder<User> {
        let query = User.query(on: db).field(\.$id).field(\.$name).field(\.$imageURL).field(\.$color)
            .field(\.$order).field(\.$primaryRole).field(\.$roles)
            .field(\.$longDescription).field(\.$shortDescription).field(\.$isVerifiedArtist)
        for key in User().$socials.keys { query.field(.path([key], schema: User.schema)) }
        return query
    }

    func toDTO() -> UserDTOV1 {
        .init(id: id, name: name, imageURL: imageURL, color: color,
              longDescription: longDescription, shortDescription: shortDescription,
              order: order, primaryRole: primaryRole, roles: roles, socials: socials,
              isVerifiedArtist: isVerifiedArtist, authorizedPublishers: nil)
    }

    var cacheCost: Int {
        256 + roles.count * 32 + publicStringCost([
            name, imageURL.absoluteString, color, longDescription, shortDescription,
            socials.facebook, socials.twitter, socials.linkedin, socials.instagram, socials.bluesky,
            socials.github, socials.mastodon, socials.website, socials.youtube, socials.kofi,
            socials.patreon, socials.buymeacoffee, socials.paypal, socials.venmo, socials.cashapp
        ])
    }
}

struct PublicWallpaperRecord: Sendable {
    let id: UUID
    let ownerID: UUID?
    let createdAt: Date?
    let lastUpdateDate: Date?
    let name: String
    let imageURL: URL
    let proxyImageURL: URL
    let aiUse: String
    let tags: [String]
    let keywords: [String]

    init(_ wallpaper: Wallpaper) throws {
        id = try wallpaper.requireID()
        ownerID = wallpaper.ownerID
        createdAt = wallpaper.createdAt
        lastUpdateDate = wallpaper.lastUpdateDate
        name = wallpaper.name
        imageURL = wallpaper.imageURL
        proxyImageURL = wallpaper.proxyImageURL
        aiUse = wallpaper.aiUse
        tags = wallpaper.tags
        keywords = wallpaper.keywords
    }

    func toDTO(artists: [UserDTOV1], collections: [WallpaperCollectionDTOV1]?) -> WallpaperDTOV1 {
        .init(id: id, lastUpdateDate: lastUpdateDate, name: name, imageURL: imageURL,
              proxyImageURL: proxyImageURL, artists: artists, collections: collections,
              aiUse: aiUse, tags: tags, keywords: keywords, ownerID: ownerID, createdAt: createdAt)
    }

    func toSummaryDTO(artists: [UserDTOV1]) -> WallpaperSummaryDTOV1 {
        .init(id: id, lastUpdateDate: lastUpdateDate, name: name, imageURL: imageURL,
              proxyImageURL: proxyImageURL, artists: artists, aiUse: aiUse,
              tags: tags, keywords: keywords, createdAt: createdAt)
    }

    var cacheCost: Int {
        256 + publicStringCost([name, imageURL.absoluteString, proxyImageURL.absoluteString, aiUse])
            + publicStringCost(tags.map(Optional.some)) + publicStringCost(keywords.map(Optional.some))
    }
}

struct PublicCollectionRecord: Sendable {
    let id: UUID
    let ownerID: UUID?
    let createdAt: Date?
    let lastUpdateDate: Date?
    let name: String
    let description: String?
    let isExclusive: Bool
    let isApproved: Bool
    let reviewState: CollectionReviewState
    let aiUse: String
    let tags: [String]
    let wallpaperSize: WallpaperCollectionSizeDTOV1?
    let adventDetails: AdventOfWallpaperDetailsDTOV1?

    init(_ collection: WallpaperCollection) throws {
        id = try collection.requireID()
        ownerID = collection.ownerID
        createdAt = collection.createdAt
        lastUpdateDate = collection.lastUpdateDate
        name = collection.name
        description = collection.collectionDescription
        isExclusive = collection.isExclusive
        isApproved = collection.isApproved
        reviewState = collection.reviewState ?? (collection.isApproved ? .approved : .pending)
        aiUse = collection.aiUse
        tags = collection.tags
        wallpaperSize = collection.collectionWallpaperSize.toDTO()
        adventDetails = collection.adventOfWallpaperDetails.toDTO()
    }

    func toDTO(wallpapers: [WallpaperDTOV1], artists: [UserDTOV1]) -> WallpaperCollectionDTOV1 {
        .init(id: id, lastUpdateDate: lastUpdateDate, name: name, isExclusive: isExclusive,
              artists: artists, aiUse: aiUse, tags: tags, wallpapers: wallpapers,
              isApproved: isApproved, ownerID: ownerID, reviewState: reviewState,
              description: description, createdAt: createdAt,
              collectionWallpaperSize: wallpaperSize, adventOfWallpaperDetails: adventDetails)
    }

    func toDTONoWallpapers(artists: [UserDTOV1]) -> WallpaperCollectionDTOV1 {
        .init(id: id, lastUpdateDate: lastUpdateDate, name: name, isExclusive: isExclusive,
              artists: artists, aiUse: aiUse, tags: tags, wallpapers: nil,
              isApproved: isApproved, ownerID: ownerID, reviewState: reviewState,
              description: description, createdAt: createdAt,
              collectionWallpaperSize: wallpaperSize, adventOfWallpaperDetails: adventDetails)
    }

    var cacheCost: Int {
        256 + publicStringCost([name, description, aiUse]) + publicStringCost(tags.map(Optional.some))
    }
}

/// Conservative payload estimate for admission, including per-string storage overhead.
private func publicStringCost(_ values: [String?]) -> Int {
    values.reduce(0) { total, value in total + (value.map { $0.utf8.count + 32 } ?? 0) }
}
