import Fluent
import Vapor

/// Checks shared catalog ownership, artist consent, and publication requirements.
enum CatalogAccess {
    /// Requires a profile to own a catalog resource.
    ///
    /// - Parameters:
    ///   - ownerID: The resource's saved owner UUID, or `nil` if it has no owner.
    ///   - user: The acting profile, including during impersonation.
    /// - Throws: HTTP 403 if ownership is absent or belongs to another profile.
    /// - Note: Administrator or moderator access does not bypass this check.
    static func requireOwner(_ ownerID: UUID?, user: User) throws {
        guard let ownerID, ownerID == (try user.requireID()) else {
            throw Abort(.forbidden, reason: "Only the owner can change this content")
        }
    }

    /// Returns a wallpaper protected for editing with its collection scope.
    ///
    /// - Parameters:
    ///   - id: The wallpaper's backend UUID.
    ///   - additionalCollectionIDs: Target collections needed by the caller's edit.
    ///   - db: The active mutation transaction.
    /// - Returns: The current wallpaper after its collection scope has been checked.
    /// - Throws: HTTP 404 if the wallpaper is missing, or HTTP 409 if its current memberships
    ///   include a collection outside the locked scope.
    /// - Important: Hold the acting user's row lock first. Use the returned model and the same
    ///   transaction for the edit. Do not add collection locks after this call.
    static func lockWallpaper(id: UUID, additionalCollectionIDs: [UUID] = [], on db: any Database) async throws -> Wallpaper {
        guard let initial = try await Wallpaper.find(id, on: db) else { throw Abort(.notFound) }
        let collectionIDs = try await initial.$collections.get(on: db).map { try $0.requireID() }
        let lockedIDs = Set(collectionIDs + additionalCollectionIDs)
        try await DatabaseRows.lock(WallpaperCollection.self, ids: Array(lockedIDs), on: db)
        try await DatabaseRows.lock(Wallpaper.self, id: id, on: db)
        guard let current = try await Wallpaper.find(id, on: db) else { throw Abort(.notFound) }
        let currentIDs = try await current.$collections.get(on: db).map { try $0.requireID() }
        guard Set(currentIDs).isSubset(of: lockedIDs) else {
            throw Abort(.conflict, reason: "Wallpaper collections changed. Refresh and try again")
        }
        return current
    }

    /// Withdraws collection approval after a catalog change.
    ///
    /// - Parameters:
    ///   - collection: The saved collection affected by the change.
    ///   - db: The mutation transaction holding the collection's row lock.
    /// - Throws: A database or replication-capture error.
    /// - Note: Rejected and draft review states are kept, while other states become pending.
    static func invalidate(_ collection: WallpaperCollection, on db: any Database) async throws {
        let wasApproved = collection.isApproved
        collection.isApproved = false
        if collection.reviewState != .rejected && collection.reviewState != .draft {
            collection.reviewState = .pending
        }
        try await collection.save(on: db)
        if wasApproved {
            try await FirebaseReplication.enqueueUnpublication(id: collection.requireID(), on: db)
        }
    }

    /// Checks artist consent for the caller's target collections.
    ///
    /// - Parameters:
    ///   - ids: The artist UUIDs to credit, with at least one required.
    ///   - user: The acting profile requesting attribution.
    ///   - collectionIDs: Every collection in which the work will appear.
    ///   - db: The database used to check invitations and collection ownership.
    /// - Throws: HTTP 400 for an empty artist list, or HTTP 403 when another artist lacks
    ///   accepted credit permission in any target collection.
    /// - Important: Standalone work can credit only the caller. This does not check that
    ///   every artist exists, so creation must validate the referenced profiles separately.
    static func validateArtists(_ ids: [UUID], user: User, collectionIDs: [UUID], on db: any Database) async throws {
        guard !ids.isEmpty else { throw Abort(.badRequest, reason: "At least one artist is required") }
        for id in Set(ids) where id != (try user.requireID()) {
            guard !collectionIDs.isEmpty else { throw Abort(.forbidden, reason: "Choose a collection before crediting other artists") }
            for collectionID in Set(collectionIDs) {
                guard try await CollaborationAccess.canCredit(artistID: id, collectionID: collectionID, on: db) else {
                    throw Abort(.forbidden, reason: "Artist has not consented to credit in this collection")
                }
            }
        }
    }

}
