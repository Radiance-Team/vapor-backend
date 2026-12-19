import Fluent
import Foundation

/// Immutable public profiles and credit IDs shared by public catalog snapshots.
struct PublicWallpaperCredits: Sendable {
    let artistsByID: [UUID: PublicUserRecord]
    let artistIDsByWallpaper: [UUID: [UUID]]

    static let empty = Self(artistsByID: [:], artistIDsByWallpaper: [:])

    static func load(wallpaperIDs: [UUID], additionalArtistIDs: [UUID] = [],
                     on db: any Database) async throws -> Self {
        let credits = wallpaperIDs.isEmpty ? [] : try await WallpaperArtistPivot.query(on: db)
            .filter(\.$wallpaper.$id ~~ wallpaperIDs).field(\.$wallpaper.$id).field(\.$artist.$id).all()
        let artistIDs = Set(credits.map { $0.$artist.id } + additionalArtistIDs)
        let models = artistIDs.isEmpty ? [] : try await PublicUserRecord.query(on: db)
            .filter(\.$id ~~ Array(artistIDs)).all()
        let artists = try Dictionary(uniqueKeysWithValues: models.map {
            (try $0.requireID(), try PublicUserRecord($0))
        })
        return .init(artistsByID: artists, artistIDsByWallpaper: Dictionary(grouping: credits, by: { $0.$wallpaper.id })
            .mapValues { $0.map { $0.$artist.id } })
    }

    func publicProfiles() -> [UUID: UserDTOV1] { artistsByID.mapValues { $0.toDTO() } }

    func artists(for wallpaperID: UUID, profiles: [UUID: UserDTOV1]) -> [UserDTOV1] {
        (artistIDsByWallpaper[wallpaperID] ?? []).compactMap { profiles[$0] }
    }

    var cacheCost: Int {
        artistsByID.values.reduce(128) { $0 + 64 + $1.cacheCost }
            + artistIDsByWallpaper.values.reduce(0) { $0 + 64 + $1.count * 32 }
    }
}
