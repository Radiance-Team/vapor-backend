import Fluent
import Vapor

/// Search matching and bounded-query assembly for public catalog results.
enum WallpaperSearch {
    /// Extracts usable search words from free-form text.
    ///
    /// - Parameter query: The search text entered by the caller.
    /// - Returns: Lowercase letter/number tokens of at least two characters, in input order, with duplicates removed. Single character queries are also supported and just mirror out in the same format.
    /// - Note: An empty result is valid here and the HTTP search handler should reject it.
    static func tokens(from query: String) -> [String] {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).count > 1 else {
            return Array(arrayLiteral: query.lowercased())
        }
        
        var seen = Set<String>()
        return query
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 2 && seen.insert($0).inserted }
    }

    /// Validates the HTTP search budget before acquiring a database connection.
    static func validatedTokens(from query: String) throws -> [String] {
        guard query.utf8.count <= 512 else {
            throw Abort(.badRequest, reason: "Search query must be at most 512 UTF-8 bytes")
        }
        let tokens = tokens(from: query)
        guard !tokens.isEmpty else { throw Abort(.badRequest, reason: "Search query is required") }
        guard tokens.count <= 16 else {
            throw Abort(.badRequest, reason: "Search query must contain at most 16 distinct words")
        }
        return tokens
    }

    /// Loads public records and relationships for a wallpaper page or discovery sample.
    ///
    /// - Parameters:
    ///   - wallpapers: Public database records in the selected display order.
    ///   - db: The read transaction containing the selected wallpapers.
    /// - Returns: Immutable wallpaper records in the same order, with credited artists and approved
    ///   collection records. Each collection includes all of its distinct credited artists.
    /// - Throws: A database error or a missing model-ID error.
    /// - Important: This does not filter the input wallpapers for public visibility. Use an
    ///   already-visible page and the same read transaction for the query and result assembly.
    static func resultRecords(_ wallpapers: [PublicWallpaperRecord],
                              on db: any Database) async throws -> PublicWallpaperResultRecords {
        guard !wallpapers.isEmpty else { return .empty }
        let wallpaperIDs = wallpapers.map(\.id)
        let memberships = try await WallpaperCollectionWallpaperPivot.query(on: db)
            .join(WallpaperCollection.self,
                  on: \WallpaperCollectionWallpaperPivot.$wallpaperCollection.$id == \WallpaperCollection.$id)
            .filter(WallpaperCollection.self, \.$isApproved == true)
            .filter(\.$wallpaper.$id ~~ wallpaperIDs)
            .field(\.$wallpaper.$id).field(\.$wallpaperCollection.$id).all()
        let collectionIDs = Array(Set(memberships.map { $0.$wallpaperCollection.id }))
        let collections = try await WallpaperCollection.query(on: db).filter(\.$id ~~ collectionIDs).all()
        let artistMemberships = try await WallpaperCollectionWallpaperPivot.query(on: db)
            .join(WallpaperArtistPivot.self,
                  on: \WallpaperArtistPivot.$wallpaper.$id == \WallpaperCollectionWallpaperPivot.$wallpaper.$id)
            .filter(\.$wallpaperCollection.$id ~~ collectionIDs)
            .field(\.$wallpaperCollection.$id)
            .field(WallpaperArtistPivot.self, \.$artist.$id)
            .unique().all()
        let collectionArtists = try artistMemberships.map { membership in
            (collectionID: membership.$wallpaperCollection.id,
             artistID: try membership.joined(WallpaperArtistPivot.self).$artist.id)
        }
        let credits = try await PublicWallpaperCredits.load(wallpaperIDs: wallpaperIDs,
                                                           additionalArtistIDs: collectionArtists.map(\.artistID), on: db)
        let collectionsByID = try Dictionary(uniqueKeysWithValues: collections.map { collection in
            (try collection.requireID(), try PublicCollectionRecord(collection))
        })
        return .init(wallpapers: wallpapers, credits: credits, collectionsByID: collectionsByID,
                     collectionIDsByWallpaper: Dictionary(grouping: memberships, by: { $0.$wallpaper.id })
                        .mapValues { $0.map { $0.$wallpaperCollection.id } },
                     artistIDsByCollection: Dictionary(grouping: collectionArtists, by: \.collectionID)
                        .mapValues { $0.map(\.artistID) })
    }
}
