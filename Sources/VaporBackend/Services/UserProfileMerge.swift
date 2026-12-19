import Fluent
import Vapor

/// Consolidates a Clerk-linked account into the verified, unlinked imported profile.
enum UserProfileMerge {
    /// Moves a linked profile's work and credentials into an imported profile.
    ///
    /// - Parameters:
    ///   - source: The Clerk-linked profile to remove.
    ///   - target: The unlinked profile whose UUID and public fields must survive.
    ///   - db: The active identity-link transaction holding both users' row locks.
    /// - Throws: HTTP 409 for an unlinked source, unfinished image operations, or changed
    ///   relationships. Also propagates database and replication-capture errors.
    /// - Important: The caller must verify the intended account owner, then set and save the
    ///   target's Clerk link and access role and record the link audit in the same transaction.
    ///   This function removes the source profile without completing that link itself.
    /// - Note: A source linked by an earlier administrative audit merges like a signup profile.
    ///   The caller's new audit records the merge, and the source's audits keep its old UUID.
    /// - Note: The source's Firebase mapping moves to an unmapped target. If both profiles
    ///   have mappings, the target's mapping survives. The source's destination is queued
    ///   for deletion only while Firebase replication is enabled and import mode is disabled.
    static func merge(source: User, into target: User, on db: any Database) async throws {
        let sourceID = try source.requireID()
        let targetID = try target.requireID()
        guard let clerkID = source.clerkID, !clerkID.isEmpty else { throw Abort(.conflict) }
        // Provider operations run outside DB transactions. Wait for them to finish rather
        // than moving an asset while an in-flight operation still uses its old owner.
        guard try await UploadAsset.query(on: db).filter(\.$ownerID == sourceID).group(.or, {
            $0.filter(\.$state == .uploading).filter(\.$state == .deleting)
        }).count() == 0 else {
            throw Abort(.conflict, reason: "Finish pending uploads or image cleanup before merging this profile")
        }
        try await movePublishers(source: source, target: target, on: db)
        try await moveCatalog(sourceID: sourceID, targetID: targetID, on: db)
        try await User.AccessKey.query(on: db).filter(\.$user.$id == sourceID)
            .set(\.$user.$id, to: targetID).update()
        try await UploadAsset.query(on: db).filter(\.$ownerID == sourceID)
            .set(\.$ownerID, to: targetID).update()
        // The imported picture is authoritative. Cancel queued updates for the discarded profile.
        try await ClerkProfileUpdate.query(on: db).filter(\.$userID ~~ [sourceID, targetID]).delete()
        let deletions = try await reconcileFirebaseMapping(sourceID: sourceID, targetID: targetID, on: db)
        try await source.delete(on: db)
        try await FirebaseReplication.enqueueDeletion(deletions, on: db)
        try await FirebaseReplication.enqueueUser(id: targetID, on: db)
        // Permanent audit/import receipts retain the original UUID as history and replay tombstones.
    }

    private static func moveCatalog(sourceID: UUID, targetID: UUID, on db: any Database) async throws {
        let wallpapers = try await Wallpaper.query(on: db).group(.or) {
            $0.filter(\.$ownerID == sourceID).filter(\.$ownerID == targetID)
        }.all()
        let credits = try await WallpaperArtistPivot.query(on: db).filter(\.$artist.$id == sourceID).all()
        let wallpaperIDs = Set(try wallpapers.map { try $0.requireID() } + credits.map { $0.$wallpaper.id })
        let memberships = try await WallpaperCollectionWallpaperPivot.query(on: db)
            .filter(\.$wallpaper.$id ~~ Array(wallpaperIDs)).all()
        let collections = try await WallpaperCollection.query(on: db).filter(\.$ownerID == sourceID).all()
        let grants = try await CollaborationGrant.query(on: db).group(.or) {
            $0.filter(\.$ownerID == sourceID).filter(\.$inviteeID == sourceID)
        }.all()
        let collectionIDs = Set(try collections.map { try $0.requireID() }
            + memberships.map { $0.$wallpaperCollection.id } + grants.map(\.collectionID))
        // Match catalog mutations: users, collections, then wallpapers, each in UUID order.
        try await DatabaseRows.lock(WallpaperCollection.self, ids: Array(collectionIDs), on: db)
        try await DatabaseRows.lock(Wallpaper.self, ids: Array(wallpaperIDs), on: db)
        let currentCredits = try await WallpaperArtistPivot.query(on: db).filter(\.$artist.$id == sourceID).all()
        let currentMemberships = try await WallpaperCollectionWallpaperPivot.query(on: db)
            .filter(\.$wallpaper.$id ~~ Array(wallpaperIDs)).all()
        let currentGrants = try await CollaborationGrant.query(on: db).group(.or) {
            $0.filter(\.$ownerID == sourceID).filter(\.$inviteeID == sourceID)
        }.all()
        guard Set(currentCredits.map { $0.$wallpaper.id }).isSubset(of: wallpaperIDs),
              Set(currentMemberships.map { $0.$wallpaperCollection.id } + currentGrants.map(\.collectionID))
                .isSubset(of: collectionIDs) else {
            throw Abort(.conflict, reason: "Profile relationships changed during merging. Refresh and try again")
        }
        let creditedWallpapers = Set(currentCredits.map { $0.$wallpaper.id })
        let attributionCollections = Set(currentMemberships.filter { creditedWallpapers.contains($0.$wallpaper.id) }
            .map { $0.$wallpaperCollection.id })
        var previousCollectionArtists: [UUID: [String]] = [:]
        for id in attributionCollections {
            previousCollectionArtists[id] = try await collectionArtistNames(id: id, on: db)
        }
        // Moving private ownership must preserve public catalog timestamps.
        for collection in try await WallpaperCollection.query(on: db).filter(\.$ownerID == sourceID).all() {
            try await WallpaperCollection.query(on: db).filter(\.$id == collection.requireID())
                .set(\.$ownerID, to: targetID).set(\.$lastUpdateDate, to: collection.lastUpdateDate).update()
        }
        for wallpaper in try await Wallpaper.query(on: db).filter(\.$ownerID == sourceID).all() {
            try await Wallpaper.query(on: db).filter(\.$id == wallpaper.requireID())
                .set(\.$ownerID, to: targetID).set(\.$lastUpdateDate, to: wallpaper.lastUpdateDate).update()
        }
        var changedWallpapers = Set<UUID>()
        for credit in currentCredits {
            guard let wallpaper = try await Wallpaper.find(credit.$wallpaper.id, on: db) else { continue }
            let before = try await wallpaper.$artists.query(on: db).sort(\.$id).all().map(\.name)
            let existing = try await WallpaperArtistPivot.query(on: db).filter(\.$artist.$id == targetID)
                .filter(\.$wallpaper.$id == credit.$wallpaper.id).first()
            if existing != nil {
                try await credit.delete(on: db)
            } else {
                credit.$artist.id = targetID
                try await credit.save(on: db)
            }
            let after = try await wallpaper.$artists.query(on: db).sort(\.$id).all().map(\.name)
            if before != after { changedWallpapers.insert(credit.$wallpaper.id) }
        }
        // Update only identity fields so concurrent acceptance/revocation state cannot be overwritten.
        try await CollaborationGrant.query(on: db).filter(\.$ownerID == sourceID)
            .set(\.$ownerID, to: targetID).update()
        try await CollaborationGrant.query(on: db).filter(\.$inviteeID == sourceID)
            .set(\.$inviteeID, to: targetID).update()
        var changedCollections = Set(currentMemberships.filter { changedWallpapers.contains($0.$wallpaper.id) }
            .map { $0.$wallpaperCollection.id })
        // Identity consolidation can reorder aggregate artists even when each
        // individual wallpaper still projects the same single display name.
        for id in attributionCollections {
            if try await collectionArtistNames(id: id, on: db) != previousCollectionArtists[id] {
                changedCollections.insert(id)
            }
        }
        for id in changedCollections.sorted(by: { $0.uuidString < $1.uuidString }) {
            try await FirebaseReplication.enqueueCollection(id: id, on: db)
        }
    }

    private static func collectionArtistNames(id: UUID, on db: any Database) async throws -> [String] {
        guard let collection = try await WallpaperCollection.find(id, on: db) else { return [] }
        let wallpapers = try await collection.$wallpapers.query(on: db).with(\.$artists).all()
        var artists: [UUID: String] = [:]
        for artist in wallpapers.flatMap(\.artists) { artists[try artist.requireID()] = artist.name }
        return artists.keys.sorted { $0.uuidString < $1.uuidString }.map { artists[$0]! }
    }

    private static func movePublishers(source: User, target: User, on db: any Database) async throws {
        let sourceID = try source.requireID()
        let targetID = try target.requireID()
        target.authorizedPublishers = normalized(target.authorizedPublishers + source.authorizedPublishers,
                                                sourceID: sourceID, targetID: targetID, ownerID: targetID)
        let references = try await User.query(on: db).all().filter {
            $0.id != sourceID && $0.id != targetID && $0.authorizedPublishers.contains(sourceID)
        }
        try await DatabaseRows.lock(User.self, ids: references.map { try $0.requireID() }, on: db)
        for reference in references {
            guard let current = try await User.find(reference.id, on: db) else { continue }
            current.authorizedPublishers = normalized(current.authorizedPublishers, sourceID: sourceID,
                                                     targetID: targetID, ownerID: try current.requireID())
            try await current.save(on: db)
        }
    }

    private static func normalized(_ ids: [UUID], sourceID: UUID, targetID: UUID, ownerID: UUID) -> [UUID] {
        var seen = Set<UUID>()
        return ids.map { $0 == sourceID ? targetID : $0 }.filter { $0 != ownerID && seen.insert($0).inserted }
    }

    private static func reconcileFirebaseMapping(
        sourceID: UUID, targetID: UUID, on db: any Database
    ) async throws -> [FirebaseDeletionIntent] {
        guard let sourceMapping = try await FirebaseDocumentMapping.query(on: db)
            .filter(\.$kind == .user).filter(\.$entityID == sourceID).first() else { return [] }
        let targetMapping = try await FirebaseDocumentMapping.query(on: db)
            .filter(\.$kind == .user).filter(\.$entityID == targetID).first()
        if targetMapping == nil {
            sourceMapping.entityID = targetID
            try await sourceMapping.save(on: db)
            return []
        }
        return try await FirebaseReplication.captureDeletion(kind: .user, id: sourceID, on: db)
    }
}
