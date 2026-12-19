import Fluent
import Foundation

/// A public database snapshot, including selected order and relationship IDs.
/// No mutable Fluent models, encoded responses, or assembled DTOs are retained.
struct PublicWallpaperResultRecords: Sendable {
    let wallpapers: [PublicWallpaperRecord]
    let credits: PublicWallpaperCredits
    let collectionsByID: [UUID: PublicCollectionRecord]
    let collectionIDsByWallpaper: [UUID: [UUID]]
    let artistIDsByCollection: [UUID: [UUID]]

    static let empty = Self(wallpapers: [], credits: .empty, collectionsByID: [:],
                            collectionIDsByWallpaper: [:], artistIDsByCollection: [:])

    func toDTOs() -> [WallpaperDTOV1] {
        let artists = credits.publicProfiles()
        let collections = collectionsByID.mapValues { collection in
            collection.toDTONoWallpapers(artists: (artistIDsByCollection[collection.id] ?? []).compactMap { artists[$0] })
        }
        return wallpapers.map { wallpaper in
            wallpaper.toDTO(
                artists: credits.artists(for: wallpaper.id, profiles: artists),
                collections: (collectionIDsByWallpaper[wallpaper.id] ?? []).compactMap { collections[$0] }
            )
        }
    }

    func toDTO(_ wallpaper: PublicWallpaperRecord) -> WallpaperDTOV1 {
        let artists = credits.publicProfiles()
        let collections = (collectionIDsByWallpaper[wallpaper.id] ?? []).compactMap { id in
            collectionsByID[id]?.toDTONoWallpapers(artists: (artistIDsByCollection[id] ?? []).compactMap { artists[$0] })
        }
        return wallpaper.toDTO(artists: credits.artists(for: wallpaper.id, profiles: artists), collections: collections)
    }

    var cacheCost: Int {
        let records = wallpapers.reduce(256) { $0 + $1.cacheCost }
            + credits.cacheCost
            + collectionsByID.values.reduce(0) { $0 + 64 + $1.cacheCost }
        let relationships = [collectionIDsByWallpaper, artistIDsByCollection]
            .reduce(0) { total, index in total + index.values.reduce(0) { $0 + 64 + $1.count * 32 } }
        return records + relationships
    }
}

/// A detail cache value always contains the requested wallpaper and its public context.
struct PublicWallpaperDetailRecords: Sendable {
    let wallpaper: PublicWallpaperRecord
    private let results: PublicWallpaperResultRecords

    init(_ model: Wallpaper, on db: any Database) async throws {
        wallpaper = try PublicWallpaperRecord(model)
        results = try await WallpaperSearch.resultRecords([wallpaper], on: db)
    }

    func toDTO() -> WallpaperDTOV1 { results.toDTO(wallpaper) }
    var cacheCost: Int { 64 + results.cacheCost }
}

/// Artist pages retain wallpaper records and public credits, without collection graphs.
struct PublicWallpaperSummaryPageRecords: Sendable {
    let wallpapers: [PublicWallpaperRecord]
    let credits: PublicWallpaperCredits
    let metadata: PageMetadata

    init(_ page: Page<Wallpaper>, on db: any Database) async throws {
        wallpapers = try page.items.map(PublicWallpaperRecord.init)
        credits = try await .load(wallpaperIDs: wallpapers.map(\.id), on: db)
        metadata = page.metadata
    }

    func toDTOPage() -> Page<WallpaperSummaryDTOV1> {
        let artists = credits.publicProfiles()
        return .init(items: wallpapers.map { $0.toSummaryDTO(artists: credits.artists(for: $0.id, profiles: artists)) },
                     metadata: metadata)
    }

    var cacheCost: Int { wallpapers.reduce(64 + credits.cacheCost) { $0 + $1.cacheCost } }
}

/// Pagination metadata and its complete public database snapshot expire together.
struct PublicWallpaperPageRecords: Sendable {
    let results: PublicWallpaperResultRecords
    let metadata: PageMetadata

    /// The caller must select a public page and load its relationships in the same read snapshot.
    init(_ page: Page<Wallpaper>, on db: any Database) async throws {
        results = try await WallpaperSearch.resultRecords(page.items.map(PublicWallpaperRecord.init), on: db)
        metadata = page.metadata
    }

    func toDTOPage() -> Page<WallpaperDTOV1> {
        .init(items: results.toDTOs(), metadata: metadata)
    }

    var cacheCost: Int { 64 + results.cacheCost }
}
