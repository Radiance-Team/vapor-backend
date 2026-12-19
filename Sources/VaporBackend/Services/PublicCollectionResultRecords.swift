import Fluent
import Foundation

/// Ordered public collection contents, with deduplicated wallpaper and artist records.
struct PublicCollectionResultRecords: Sendable {
    let collections: [PublicCollectionRecord]
    let wallpapersByID: [UUID: PublicWallpaperRecord]
    let wallpaperIDsByCollection: [UUID: [UUID]]
    let credits: PublicWallpaperCredits

    /// The caller selects approved collections and loads their contents in the same read transaction.
    static func load(_ models: [WallpaperCollection], on db: any Database) async throws -> Self {
        let collections = try models.map(PublicCollectionRecord.init)
        guard !collections.isEmpty else {
            return .init(collections: [], wallpapersByID: [:], wallpaperIDsByCollection: [:], credits: .empty)
        }
        let memberships = try await WallpaperCollectionWallpaperPivot.query(on: db)
            .filter(\.$wallpaperCollection.$id ~~ collections.map(\.id))
            .sort(\.$wallpaperCollection.$id).sort(\.$order).sort(\.$wallpaper.$id)
            .field(\.$wallpaperCollection.$id).field(\.$wallpaper.$id).all()
        let wallpaperIDs = Array(Set(memberships.map { $0.$wallpaper.id }))
        let wallpapers = wallpaperIDs.isEmpty ? [] : try await Wallpaper.query(on: db).filter(\.$id ~~ wallpaperIDs).all()
        let wallpapersByID = try Dictionary(uniqueKeysWithValues: wallpapers.map {
            (try $0.requireID(), try PublicWallpaperRecord($0))
        })
        return try await .init(collections: collections, wallpapersByID: wallpapersByID,
                              wallpaperIDsByCollection: Dictionary(grouping: memberships, by: { $0.$wallpaperCollection.id })
                                .mapValues { $0.map { $0.$wallpaper.id } },
                              credits: .load(wallpaperIDs: wallpaperIDs, on: db))
    }

    func toDTOs() -> [WallpaperCollectionDTOV1] {
        let artists = credits.publicProfiles()
        let wallpapers = wallpaperDTOs(profiles: artists)
        return collections.map { toDTO($0, profiles: artists, wallpapers: wallpapers) }
    }

    func toDTO(_ collection: PublicCollectionRecord) -> WallpaperCollectionDTOV1 {
        let artists = credits.publicProfiles()
        return toDTO(collection, profiles: artists, wallpapers: wallpaperDTOs(profiles: artists))
    }

    private func wallpaperDTOs(profiles: [UUID: UserDTOV1]) -> [UUID: WallpaperDTOV1] {
        wallpapersByID.mapValues { $0.toDTO(artists: credits.artists(for: $0.id, profiles: profiles), collections: nil) }
    }

    private func toDTO(_ collection: PublicCollectionRecord, profiles: [UUID: UserDTOV1],
                       wallpapers: [UUID: WallpaperDTOV1]) -> WallpaperCollectionDTOV1 {
        let ids = wallpaperIDsByCollection[collection.id] ?? []
        var seen = Set<UUID>()
        let artists = ids.flatMap { credits.artistIDsByWallpaper[$0] ?? [] }
            .filter { seen.insert($0).inserted }.compactMap { profiles[$0] }
        return collection.toDTO(wallpapers: ids.compactMap { wallpapers[$0] }, artists: artists)
    }

    var cacheCost: Int {
        collections.reduce(128 + credits.cacheCost) { $0 + $1.cacheCost }
            + wallpapersByID.values.reduce(0) { $0 + 64 + $1.cacheCost }
            + wallpaperIDsByCollection.values.reduce(0) { $0 + 64 + $1.count * 32 }
    }
}

struct PublicCollectionPageRecords: Sendable {
    let results: PublicCollectionResultRecords
    let metadata: PageMetadata

    init(_ page: Page<WallpaperCollection>, on db: any Database) async throws {
        results = try await .load(page.items, on: db)
        metadata = page.metadata
    }

    func toDTOPage() -> Page<WallpaperCollectionDTOV1> { .init(items: results.toDTOs(), metadata: metadata) }
    var cacheCost: Int { 64 + results.cacheCost }
}

struct PublicCollectionDetailRecords: Sendable {
    let collection: PublicCollectionRecord
    private let results: PublicCollectionResultRecords

    init(_ model: WallpaperCollection, on db: any Database) async throws {
        collection = try PublicCollectionRecord(model)
        results = try await .load([model], on: db)
    }

    func toDTO() -> WallpaperCollectionDTOV1 { results.toDTO(collection) }
    var cacheCost: Int { 64 + results.cacheCost }
}
