import Fluent
import Vapor

/// Checks accepted collaboration permissions for a collection.
///
/// ## Overview
///
/// A permission applies only while the invitation is accepted, unrevoked, and issued
/// by the collection's current owner.
enum CollaborationAccess {
    /// Checks whether a profile has consented to credit in a collection.
    ///
    /// - Parameters:
    ///   - artistID: The invited profile's backend UUID.
    ///   - collectionID: The target collection's backend UUID.
    ///   - db: The database holding collections and invitations.
    /// - Returns: `true` for an effective accepted grant, or `false` for a missing or ownerless
    ///   collection, or when no effective grant exists.
    /// - Throws: A database error if permissions cannot be checked.
    static func canCredit(artistID: UUID, collectionID: UUID, on db: any Database) async throws -> Bool {
        try await permits(.credit, userID: artistID, collectionID: collectionID, on: db)
    }
    /// Checks whether a profile has permission to edit metadata in a collection.
    ///
    /// - Parameters:
    ///   - userID: The invited profile's backend UUID.
    ///   - collectionID: The target collection's backend UUID.
    ///   - db: The database holding collections and invitations.
    /// - Returns: `true` for an effective accepted grant, or `false` for a missing or ownerless
    ///   collection, or when no effective grant exists.
    /// - Throws: A database error if permissions cannot be checked.
    static func canEdit(userID: UUID, collectionID: UUID, on db: any Database) async throws -> Bool {
        try await permits(.edit, userID: userID, collectionID: collectionID, on: db)
    }
    /// Checks whether a profile has permission to resubmit in a collection.
    ///
    /// - Parameters:
    ///   - userID: The invited profile's backend UUID.
    ///   - collectionID: The target collection's backend UUID.
    ///   - db: The database holding collections and invitations.
    /// - Returns: `true` for an effective accepted grant, or `false` for a missing or ownerless
    ///   collection, or when no effective grant exists.
    /// - Throws: A database error if permissions cannot be checked.
    static func canSubmit(userID: UUID, collectionID: UUID, on db: any Database) async throws -> Bool {
        try await permits(.submit, userID: userID, collectionID: collectionID, on: db)
    }
    private static func permits(_ permission: CollaborationGrant.Permission, userID: UUID,
                                collectionID: UUID, on db: any Database) async throws -> Bool {
        guard let collection = try await WallpaperCollection.find(collectionID, on: db),
              let ownerID = collection.ownerID else { return false }
        let grants = try await CollaborationGrant.query(on: db)
            .filter(\.$collectionID == collectionID).filter(\.$ownerID == ownerID)
            .filter(\.$inviteeID == userID).filter(\.$revokedAt == nil).all()
        return grants.contains { $0.acceptedAt != nil && $0.permissions.contains(permission) }
    }
}
