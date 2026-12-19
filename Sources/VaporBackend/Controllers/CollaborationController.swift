import Fluent
import Vapor

/// Serves collection invitations, acceptance, permission changes, and revocation.
struct CollaborationController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let grants = routes.grouped(Authenticator()).grouped("me", "collaborations")
        grants.get(use: list)
        grants.post(use: invite)
        grants.post(":grantID", "accept", use: accept)
        grants.put(":grantID", use: update)
        grants.delete(":grantID", use: revoke)
    }
    /// GET /v1/me/collaborations Lists invitations involving the authenticated user.
    ///
    /// - Parameter req: The authenticated request.
    /// - Returns: Sent and received invitations, including pending, accepted, and revoked grants.
    func list(req: Request) async throws -> [CollaborationGrantDTOV1] {
        let id = try req.auth.require(User.self).requireID()
        let grants = try await CollaborationGrant.query(on: req.db).group(.or) {
            $0.filter(\.$ownerID == id).filter(\.$inviteeID == id)
        }.all()
        var collections: [UUID: WallpaperCollection] = [:]
        for collectionID in Set(grants.map(\.collectionID)) {
            collections[collectionID] = try await WallpaperCollection.find(collectionID, on: req.db)
        }
        return grants.map {
            CollaborationGrantDTOV1($0, collectionName: collections[$0.collectionID]?.name,
                                  collectionCreatedAt: collections[$0.collectionID]?.createdAt)
        }
    }
    /// POST /v1/me/collaborations Invites another user to collaborate on an owned collection.
    ///
    /// ## Request Body
    /// A ``CollaborationInvitationDTOV1`` containing backend UUIDs `inviteeID` and `collectionID`,
    /// and a nonempty `permissions` array of `edit`, `submit`, or `credit`:
    ///
    /// ```json
    /// {
    ///   "inviteeID":"33333333-3333-3333-3333-333333333333",
    ///   "collectionID":"11111111-1111-1111-1111-111111111111",
    ///   "permissions":["edit","submit","credit"]
    /// }
    /// ```
    ///
    /// - Parameter req: A collection owner's authenticated request.
    /// - Returns: The pending ``CollaborationGrantDTOV1``.
    /// - Important: The invitee must accept before any permission takes effect. Self-invitations are rejected.
    func invite(req: Request) async throws -> CollaborationGrantDTOV1 {
        return try await req.db.transaction { db in
            let id = try req.auth.require(User.self).requireID()
            let payload = try req.content.decode(CollaborationInvitationDTOV1.self)
            guard !payload.permissions.isEmpty, payload.inviteeID != id else { throw Abort(.badRequest) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: payload.collectionID, on: db)
            guard let collection = try await WallpaperCollection.find(payload.collectionID, on: db) else { throw Abort(.notFound) }
            guard collection.ownerID == id else { throw Abort(.forbidden) }
            guard try await User.find(payload.inviteeID, on: db) != nil else { throw Abort(.notFound) }
            let grant = CollaborationGrant(ownerID: id, inviteeID: payload.inviteeID,
                                           collectionID: payload.collectionID, permissions: payload.permissions.map { $0.toModel() })
            try await grant.save(on: db)
            return CollaborationGrantDTOV1(grant)
        }
    }
    /// POST /v1/me/collaborations/:grantID/accept Accepts a collaboration invitation.
    ///
    /// ## Path Parameters
    /// - `grantID`: The UUID of the invitation to accept.
    ///
    /// - Parameter req: The invited user's authenticated request, with no body required.
    /// - Returns: The accepted ``CollaborationGrantDTOV1``.
    /// - Important: Revoked invitations or a change in collection ownership return 409.
    func accept(req: Request) async throws -> CollaborationGrantDTOV1 {
        return try await req.db.transaction { db in
            let id = try req.auth.require(User.self).requireID()
            guard let grant = try await CollaborationGrant.find(req.parameters.get("grantID"), on: db) else { throw Abort(.notFound) }
            guard grant.inviteeID == id else { throw Abort(.forbidden) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: grant.collectionID, on: db)
            guard let grant = try await CollaborationGrant.find(grant.id, on: db) else { throw Abort(.notFound) }
            guard grant.revokedAt == nil else { throw Abort(.conflict, reason: "Invitation revoked") }
            guard let collection = try await WallpaperCollection.find(grant.collectionID, on: db),
                  collection.ownerID == grant.ownerID else { throw Abort(.conflict, reason: "Collection ownership changed") }
            grant.acceptedAt = .now
            try await grant.save(on: db)
            return CollaborationGrantDTOV1(grant)
        }
    }
    /// PUT /v1/me/collaborations/:grantID Changes roles on an existing invitation.
    /// Adding any permission requires the invitee to accept the entire grant again.
    /// Reducing permissions preserves existing acceptance.
    ///
    /// ## Path Parameters
    /// - `grantID`: The UUID of the invitation to update.
    ///
    /// ## Request Body
    /// A ``CollaborationRoleUpdateDTOV1`` containing nonempty `permissions` and the caller's
    /// last-seen `previousPermissions`. Both lists must contain no duplicates.
    ///
    /// - Parameter req: The collection owner's authenticated request containing the permissions.
    /// - Returns: The updated ``CollaborationGrantDTOV1``.
    /// - Important: Stale permissions, revocation, or changed collection ownership returns 409.
    func update(req: Request) async throws -> CollaborationGrantDTOV1 {
        try await req.db.transaction { db in
            let ownerID = try req.auth.require(User.self).requireID()
            let payload = try req.content.decode(CollaborationRoleUpdateDTOV1.self)
            let next = Set(payload.permissions.map(\.rawValue))
            let previous = Set(payload.previousPermissions.map(\.rawValue))
            guard !next.isEmpty, next.count == payload.permissions.count,
                  previous.count == payload.previousPermissions.count else { throw Abort(.badRequest) }
            guard let grant = try await CollaborationGrant.find(req.parameters.get("grantID"), on: db) else { throw Abort(.notFound) }
            guard grant.ownerID == ownerID else { throw Abort(.forbidden) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: grant.collectionID, on: db)
            guard let fresh = try await CollaborationGrant.find(grant.id, on: db),
                  let collection = try await WallpaperCollection.find(grant.collectionID, on: db) else { throw Abort(.notFound) }
            guard collection.ownerID == ownerID, fresh.revokedAt == nil else { throw Abort(.conflict) }
            let current = Set(fresh.permissions.map(\.rawValue))
            guard current == previous else { throw Abort(.conflict, reason: "Invitation roles changed. Refresh and try again.") }
            if !next.isSubset(of: current) { fresh.acceptedAt = nil }
            fresh.permissions = payload.permissions.map { $0.toModel() }
            try await fresh.save(on: db)
            return CollaborationGrantDTOV1(fresh, collectionName: collection.name)
        }
    }
    /// DELETE /v1/me/collaborations/:grantID Revokes a collaboration invitation.
    ///
    /// ## Path Parameters
    /// - `grantID`: The UUID of the invitation to revoke.
    ///
    /// - Parameter req: An authenticated request from the inviter or invitee, with no body required.
    /// - Returns: HTTP 204 No Content.
    /// - Important: Revocation is permanent and retains the grant record. It does not remove existing artist credit.
    func revoke(req: Request) async throws -> HTTPStatus {
        return try await req.db.transaction { db in
            let id = try req.auth.require(User.self).requireID()
            guard let grant = try await CollaborationGrant.find(req.parameters.get("grantID"), on: db) else { throw Abort(.notFound) }
            guard grant.ownerID == id || grant.inviteeID == id else { throw Abort(.forbidden) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: grant.collectionID, on: db)
            guard let grant = try await CollaborationGrant.find(grant.id, on: db) else { throw Abort(.notFound) }
            try await CollaborationGrant.query(on: db).filter(\.$id == grant.requireID())
                .set(\.$revokedAt, to: Date()).update()
            return .noContent
        }
    }
}
