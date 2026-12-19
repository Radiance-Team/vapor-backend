import Fluent
import Vapor

/// Imports historical profiles and ownerless catalog records without overwriting edits.
enum CatalogImport {
    /// Imports a profile or reuses a compatible historical record.
    ///
    /// - Parameters:
    ///   - input: A stable backend UUID, source receipt, and public profile fields.
    ///   - actor: The administrator responsible for the import.
    ///   - req: The request providing database access and optional Clerk identity verification.
    /// - Returns: A `created` or `existing` result with the public profile and optional Clerk ID.
    /// - Throws: HTTP 400 for invalid input or a missing Clerk account, or HTTP 409 for conflicting
    ///   receipts, metadata, or Clerk links. Also propagates verification and database errors.
    /// - Important: The caller must authorize the administrator, enable import mode, and
    ///   validate the source namespace with ``ImportRecord/validNamespace(_:)``.
    ///   Reusing a linked profile does not rewrite its metadata or permissions.
    static func profile(_ input: CatalogImportProfileRequestDTOV1, actor: User, req: Request) async throws -> CatalogImportProfileResponseDTOV1 {
        guard let id = input.profile.id else { throw Abort(.badRequest, reason: "A stable profile UUID is required") }
        let desired = try input.profile.toModel()
        desired.isVerifiedArtist = input.isVerifiedArtist
        if let subject = input.clerkID {
            guard subject.hasPrefix("user_"), subject.utf8.count <= 255,
                  subject.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  let secret = Environment.get("CLERK_SECRET_KEY"), !secret.isEmpty else {
                throw Abort(.badRequest, reason: "An external reference and configured Clerk identity are required")
            }
            guard try await ClerkProvisioning.lookupIdentity(subject: subject, secret: secret, on: req) != nil else {
                throw Abort(.badRequest, reason: "Matched Clerk account no longer exists in this tenant")
            }
        }
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, ids: [actor.requireID(), id], on: db)
            let existing = try await User.find(id, on: db)
            try await ImportRecord.record(.user, id: id, namespace: input.namespace,
                                          externalID: input.externalID, exists: existing != nil, on: db)
            if let subject = input.clerkID {
                let linked = try await User.query(on: db).filter(\.$clerkID == subject).first()
                if let linked {
                    guard linked.id == id else {
                        throw Abort(.conflict, reason: "Clerk account has a different backend UUID; resolve identities again")
                    }
                    // Reuse the real account without overwriting its profile or permissions.
                    return CatalogImportProfileResponseDTOV1(status: "existing", profile: linked.toPublicDTO(), clerkID: subject)
                }
                guard existing == nil else {
                    throw Abort(.conflict, reason: "Existing profile is unlinked; use audited account linking before resolving again")
                }
                desired.clerkID = subject
                try await desired.create(on: db)
                try await UserClerkLink(userID: id, clerkID: subject, actorID: actor.requireID(),
                                        reason: "Catalog import: administrator supplied an email-resolved Clerk identity")
                    .create(on: db)
                return CatalogImportProfileResponseDTOV1(status: "created", profile: desired.toPublicDTO(), clerkID: subject)
            }
            if let existing {
                guard try profilesMatch(existing, desired), existing.clerkID == nil,
                      existing.accessRole == .member else {
                    throw Abort(.conflict, reason: "Existing profile differs; import never overwrites profiles")
                }
            }
            if existing == nil { try await desired.create(on: db) }
            return CatalogImportProfileResponseDTOV1(status: existing == nil ? "created" : "existing",
                                                   profile: (existing ?? desired).toPublicDTO())
        }
    }

    /// Imports an ownerless collection and its wallpaper membership.
    ///
    /// - Parameters:
    ///   - input: Stable IDs, historical dates, explicit publication state, and ordered wallpapers.
    ///   - actor: The administrator responsible for the import audit.
    ///   - database: The database containing the referenced artist profiles.
    /// - Returns: A `created` or `existing` result containing the complete collection DTO.
    /// - Throws: HTTP 400 for invalid input or missing artists, or HTTP 409 for conflicting receipts,
    ///   metadata, ownership, credit, or membership. Also propagates database errors.
    /// - Important: The caller must authorize the administrator, enable import mode, and
    ///   validate the source namespace with ``ImportRecord/validNamespace(_:)``.
    ///   Import does not assign owners, establish artist consent, or create destination mappings.
    /// - Note: Input order sets the initial wallpaper order. Replays compare membership sets
    ///   and retain the existing order.
    static func collection(_ input: CatalogImportCollectionRequestDTOV1, actor: User, on database: any Database) async throws -> CatalogImportCollectionResponseDTOV1 {
        let dto = input.collection
        guard (input.recoveryNotes ?? []).allSatisfy({ $0.utf8.count <= 255 && $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              (input.recoveryNotes ?? []).count <= 20 else {
            throw Abort(.badRequest, reason: "Invalid migration recovery notes")
        }
        guard let id = dto.id, dto.lastUpdateDate != nil, dto.isApproved != nil,
              dto.ownerID == nil, dto.wallpapers == nil,
              !dto.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Set(input.wallpapers.compactMap { $0.wallpaper.id }).count == input.wallpapers.count else {
            throw Abort(.badRequest, reason: "Stable unique IDs, date, approval, name, and ownerless records are required")
        }
        return try await database.transaction { db in
            try await DatabaseRows.lock(User.self, id: actor.requireID(), on: db)
            try await DatabaseRows.lock(WallpaperCollection.self, id: id, on: db)
            let desiredIDs = Set(input.wallpapers.compactMap { $0.wallpaper.id })
            try await DatabaseRows.lock(Wallpaper.self, ids: Array(desiredIDs), on: db)
            let existing = try await WallpaperCollection.find(id, on: db)
            try await ImportRecord.record(.collection, id: id, namespace: input.namespace,
                                          externalID: input.externalID, exists: existing != nil, on: db)
            let model = try existing ?? dto.toModel()
            if let existing {
                let actualIDs = Set(try await existing.$wallpapers.get(on: db).map { try $0.requireID() })
                guard existing.ownerID == nil, collectionsMatch(existing, dto), actualIDs == desiredIDs else {
                    throw Abort(.conflict, reason: "Existing collection differs; import never overwrites catalog edits")
                }
            } else {
                model.ownerID = nil
                // Preserve source arrays verbatim rather than the normal comma/lowercase projection.
                model.tagsString = nil
                model.reviewState = dto.isApproved == true ? .approved : .pending
                try await model.create(on: db)
                // Restore both supplied historical dates together because Fluent sets both timestamps on creation.
                try await WallpaperCollection.query(on: db).filter(\.$id == id)
                    .set(\.$lastUpdateDate, to: dto.lastUpdateDate)
                    .set(\.$createdAt, to: dto.createdAt ?? model.createdAt).update()
                model.lastUpdateDate = dto.lastUpdateDate
                model.createdAt = dto.createdAt ?? model.createdAt
            }
            for (order, item) in input.wallpapers.enumerated() {
                let wall = try await importWallpaper(item, namespace: input.namespace, on: db)
                if existing == nil {
                    try await WallpaperCollectionWallpaperPivot(
                        wallpaper: wall, wallpaperCollection: model, order: order
                    ).create(on: db)
                }
            }
            if existing == nil {
                let recovery = (input.recoveryNotes ?? []).joined(separator: ", ")
                let reason = "Historical catalog import; planned publication state applied; ownership and consent unset"
                    + (recovery.isEmpty ? "" : "; recovery: " + recovery)
                try await ModerationEvent(collectionID: id, actorID: actor.requireID(), action: .submitted, reason: reason)
                    .create(on: db)
            }
            return try await CatalogImportCollectionResponseDTOV1(status: existing == nil ? "created" : "existing", collection: model.toDTO(for: db))
        }
    }

    private static func importWallpaper(_ input: CatalogImportWallpaperRequestDTOV1, namespace: String, on db: any Database) async throws -> Wallpaper {
        let dto = input.wallpaper
        guard let id = dto.id, dto.lastUpdateDate != nil, dto.ownerID == nil, dto.collections == nil,
              let artists = dto.artists, !artists.isEmpty,
              artists.allSatisfy({ $0.id != nil }) else {
            throw Abort(.badRequest, reason: "Wallpaper UUID, date, artist IDs, and an ownerless record are required")
        }
        let desired = try dto.toModel()
        desired.createdAt = dto.createdAt
        desired.keepImportedListsVerbatim()
        guard desired.imageURL.scheme == "https", desired.proxyImageURL.scheme == "https" else {
            throw Abort(.badRequest, reason: "Legacy wallpaper image URLs must use HTTPS")
        }
        let existing = try await Wallpaper.find(id, on: db)
        try await ImportRecord.record(.wallpaper, id: id, namespace: namespace,
                                      externalID: input.externalID, exists: existing != nil, on: db)
        let artistIDs = Set(artists.compactMap(\.id))
        let profiles = try await User.query(on: db).filter(\.$id ~~ Array(artistIDs)).all()
        guard profiles.count == artistIDs.count else { throw Abort(.badRequest, reason: "Import artist profiles first") }
        if let existing {
            let actualIDs = Set(try await existing.$artists.get(on: db).map { try $0.requireID() })
            guard existing.ownerID == nil, wallpapersMatch(existing, desired), actualIDs == artistIDs else {
                throw Abort(.conflict, reason: "Existing wallpaper differs; import never overwrites catalog edits")
            }
            return existing
        }
        desired.ownerID = nil
        try await desired.create(on: db)
        try await Wallpaper.query(on: db).filter(\.$id == id)
            .set(\.$lastUpdateDate, to: dto.lastUpdateDate)
            .set(\.$createdAt, to: dto.createdAt ?? desired.createdAt).update()
        desired.lastUpdateDate = dto.lastUpdateDate
        desired.createdAt = dto.createdAt ?? desired.createdAt
        for artist in profiles { try await desired.$artists.attach(artist, on: db) }
        return desired
    }

    private static func profilesMatch(_ lhs: User, _ rhs: User) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(lhs.toPublicDTO()) == encoder.encode(rhs.toPublicDTO())
            && lhs.isTeamMember == rhs.isTeamMember
    }

    private static func collectionsMatch(_ model: WallpaperCollection, _ dto: WallpaperCollectionDTOV1) -> Bool {
        model.name == dto.name && model.isExclusive == dto.isExclusive && model.isApproved == dto.isApproved
            && model.aiUse == (dto.aiUse ?? "none") && model.tags == (dto.tags ?? [])
            && model.collectionDescription == dto.description && sameDate(model.lastUpdateDate, dto.lastUpdateDate)
            && model.collectionWallpaperSize.toDTO() == dto.collectionWallpaperSize
            && model.adventOfWallpaperDetails.toDTO() == dto.adventOfWallpaperDetails
            && (dto.createdAt == nil || sameDate(model.createdAt, dto.createdAt))
    }

    private static func wallpapersMatch(_ lhs: Wallpaper, _ rhs: Wallpaper) -> Bool {
        lhs.name == rhs.name && lhs.imageURL == rhs.imageURL && lhs.proxyImageURL == rhs.proxyImageURL
            && lhs.aiUse == rhs.aiUse && lhs.tags == rhs.tags && lhs.keywords == rhs.keywords
            && sameDate(lhs.lastUpdateDate, rhs.lastUpdateDate)
            && (rhs.createdAt == nil || sameDate(lhs.createdAt, rhs.createdAt))
    }

    private static func sameDate(_ lhs: Date?, _ rhs: Date?) -> Bool {
        guard let lhs, let rhs else { return false }
        // Allow only floating-point conversion differences because PostgreSQL stores dates to microsecond precision.
        return abs(lhs.timeIntervalSince1970 - rhs.timeIntervalSince1970) < 0.000002
    }
}
