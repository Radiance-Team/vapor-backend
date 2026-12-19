import Fluent
import Foundation
import Vapor

/// Managed updates and separately authorized deletion paths.
///
/// - Important: Empty updates never imply deletion.
struct FirebaseProjection: Sendable {
    let root: String
    let documents: [MirrorDocument]
    /// The nested collection represented by the projection, if any, which is never a deletion sweep target.
    let childCollection: String?
    /// The increasing delivery number assigned by the worker before transport.
    var generation: Int = 0
    /// Exact document paths authorized by a persisted deletion or publication-withdrawal intent.
    var deletePaths: [String] = []
}

/// Captured from canonical rows before an explicit REST deletion removes their relationships.
struct FirebaseDeletionIntent: Sendable {
    let kind: ReplicationEntityKind
    let entityID: UUID
    let root: String
    let paths: [String]
}

/// Captures canonical changes and builds the legacy Firebase document representation.
///
/// - Important: Enqueue helpers use the caller’s database transaction and never contact Firebase.
enum FirebaseReplication {
    /// Import mode takes precedence over replication capture and delivery.
    static var isEnabled: Bool {
        Environment.get("FIREBASE_REPLICATION_ENABLED") == "true"
            && Environment.get("CATALOG_IMPORT_ENABLED") != "true"
    }

    /// Records an approved collection update without Firebase configuration or network I/O.
    ///
    /// - Parameters:
    ///   - id: The backend collection UUID whose projection needs refreshing.
    ///   - database: The transaction containing the source mutation.
    /// - Important: Enqueue after the source mutation using the same transaction.
    static func enqueueCollection(id: UUID, on database: any Database) async throws {
        guard isEnabled else { return }
        guard let collection = try await WallpaperCollection.find(id, on: database), collection.isApproved else { return }
        try await enqueueUpdate(kind: .collection, id: id, on: database)
    }
    private static func enqueueUpdate(kind: ReplicationEntityKind, id: UUID, on database: any Database) async throws {
        let blocked = try await ReplicationOutbox.query(on: database)
            .filter(\.$kind == kind).filter(\.$entityID == id).filter(\.$operation == .update)
            .filter(\.$blockedReason != nil).all()
        if !blocked.isEmpty {
            for event in blocked {
                event.blockedReason = nil
                event.attempts = 0
                event.nextAttemptAt = .now
                try await event.update(on: database)
            }
        } else {
            try await ReplicationOutbox(kind: kind, entityID: id).create(on: database)
        }
    }

    /// Schedules removal of a collection's published projection.
    ///
    /// - Parameters:
    ///   - id: The collection UUID being withdrawn from publication.
    ///   - database: The mutation transaction containing its current membership.
    /// - Throws: Destination-mapping, projection, or database errors.
    /// - Important: Call before changing published membership. Disabled replication or enabled import mode schedules nothing.
    static func enqueueUnpublication(id: UUID, on database: any Database) async throws {
        guard isEnabled else { return }
        let intents = try await captureDeletion(kind: .collection, id: id, on: database)
        for intent in intents where intent.root.hasPrefix("Collections/") {
            try await ReplicationOutbox(kind: .collection, entityID: id, operation: .unpublish,
                remoteRoot: intent.root, deletePaths: intent.paths).create(on: database)
        }
    }
    /// Assigns a destination to a new profile and schedules optional delivery.
    ///
    /// - Parameters:
    ///   - user: The newly saved profile.
    ///   - database: Its creation transaction.
    /// - Throws: A mapping, missing-ID, or database error.
    /// - Important: Use only for newly created profiles, not historical imports. Mapping
    ///   creation is independent of replication flags and the delivery still respects those flags.
    static func enqueueNewUser(_ user: User, on database: any Database) async throws {
        let id = try user.requireID()
        let documentID = user.clerkID.flatMap { validDocumentID($0) ? $0 : nil } ?? id.uuidString
        try await FirebaseDocumentMapping(kind: .user, entityID: id, documentID: documentID).create(on: database)
        try await enqueueUser(id: id, on: database)
    }

    /// Schedules profile delivery and optional collection-attribution refresh.
    ///
    /// - Parameters:
    ///   - id: The saved profile's backend UUID.
    ///   - refreshCollections: Whether collections containing its artist credit also need refreshing.
    ///   - database: The transaction containing the profile change.
    /// - Throws: A database or projection error.
    /// - Important: Disabled replication or enabled import mode schedules nothing.
    static func enqueueUser(id: UUID, refreshCollections: Bool = false, on database: any Database) async throws {
        guard isEnabled else { return }
        try await enqueueUpdate(kind: .user, id: id, on: database)
        // Refresh legacy collection attribution when a profile is renamed because it embeds artist names.
        if refreshCollections, let user = try await User.find(id, on: database) {
            for collection in try await user.collections(on: database).sorted(by: { $0.id!.uuidString < $1.id!.uuidString }) {
                try await enqueueCollection(id: collection.requireID(), on: database)
            }
        }
    }
    /// Captures remote paths that an explicit catalog deletion may remove.
    ///
    /// - Parameters:
    ///   - kind: The kind of canonical entity being deleted.
    ///   - id: Its backend UUID.
    ///   - database: The mutation transaction before relationships are removed.
    /// - Returns: Explicit deletion intents for known destinations, or an empty list while replication is disabled.
    /// - Throws: Destination-mapping, validation, or database errors.
    /// - Important: Capture before deleting canonical rows, then persist the intents with
    ///   ``enqueueDeletion(_:on:)`` in the same transaction. Missing data alone never authorizes deletion.
    static func captureDeletion(kind: ReplicationEntityKind, id: UUID, on database: any Database) async throws -> [FirebaseDeletionIntent] {
        guard isEnabled else { return [] }
        switch kind {
        case .collection:
            guard let collection = try await WallpaperCollection.find(id, on: database) else { return [] }
            let remoteID = try await documentID(kind: kind, id: id, on: database)
            var intents: [FirebaseDeletionIntent] = []
            let wallpapers = try await collection.$wallpapers.get(on: database)
            for namespace in ["Collections", "QueuedCollections"] {
                let root = "\(namespace)/\(remoteID)"
                var paths = [root]
                for wallpaper in wallpapers {
                    let child = try await documentID(kind: .wallpaper, id: wallpaper.requireID(), on: database)
                    paths.append("\(root)/Wallpapers/\(child)")
                }
                intents.append(.init(kind: kind, entityID: id, root: root, paths: paths))
            }
            return intents
        case .wallpaper:
            guard let wallpaper = try await Wallpaper.find(id, on: database) else { return [] }
            let remoteID = try await documentID(kind: kind, id: id, on: database)
            var intents: [FirebaseDeletionIntent] = []
            for collection in try await wallpaper.$collections.get(on: database) {
                let parent = try await documentID(kind: .collection, id: collection.requireID(), on: database)
                for namespace in ["Collections", "QueuedCollections"] {
                    let root = "\(namespace)/\(parent)"
                    intents.append(.init(kind: kind, entityID: id, root: root, paths: ["\(root)/Wallpapers/\(remoteID)"]))
                }
            }
            return intents
        case .user:
            guard try await User.find(id, on: database) != nil else { return [] }
            guard let mapping = try await FirebaseDocumentMapping.query(on: database)
                .filter(\.$kind == .user).filter(\.$entityID == id).first() else { return [] }
            let root = "Team/\(try validatedDocumentID(mapping.documentID))"
            return [.init(kind: kind, entityID: id, root: root, paths: [root])]
        }
    }
    /// Schedules explicitly authorized remote deletions.
    ///
    /// - Parameters:
    ///   - intents: Paths captured before removing canonical relationships.
    ///   - database: The same transaction as the canonical deletion.
    /// - Throws: A database error.
    /// - Important: Disabled replication or enabled import mode schedules nothing.
    static func enqueueDeletion(_ intents: [FirebaseDeletionIntent], on database: any Database) async throws {
        guard isEnabled else { return }
        for intent in intents {
            try await ReplicationOutbox(kind: intent.kind, entityID: intent.entityID, operation: .delete,
                remoteRoot: intent.root, deletePaths: intent.paths).create(on: database)
        }
    }
    /// Builds the current update or the explicitly authorized deletion for an outbox event.
    ///
    /// - Parameters:
    ///   - event: The durable update or deletion event to deliver.
    ///   - database: The worker’s consistent read transaction.
    /// - Returns: Managed updates or captured deletion paths. A recreated source UUID cancels its old deletion.
    /// - Throws: An error for an unsupported operation, entity kind, or malformed deletion event.
    static func projection(for event: ReplicationOutbox, on database: any Database) async throws -> FirebaseProjection {
        guard event.operation != .update else {
            return try await projection(kind: event.kind, id: event.entityID, on: database)
        }
        guard let root = event.remoteRoot else { throw Abort(.internalServerError, reason: "Missing explicit deletion root") }
        if event.operation == .unpublish {
            guard event.kind == .collection, root.hasPrefix("Collections/") else {
                throw Abort(.internalServerError, reason: "Invalid unpublication event")
            }
            let collection = try await WallpaperCollection.find(event.entityID, on: database)
            // Later approval cancels an earlier withdrawal. Missing sources have their own explicit deletion intent.
            let shouldWithdraw = collection.map { !$0.isApproved } ?? false
            return .init(root: root, documents: [], childCollection: nil,
                         deletePaths: shouldWithdraw ? event.deletePaths : [])
        }
        let exists: Bool
        switch event.kind {
        case .collection: exists = try await WallpaperCollection.find(event.entityID, on: database) != nil
        case .wallpaper: exists = try await Wallpaper.find(event.entityID, on: database) != nil
        case .user: exists = try await User.find(event.entityID, on: database) != nil
        }
        // A recreated canonical UUID cancels the old deletion intent.
        return .init(root: root, documents: [], childCollection: nil, deletePaths: exists ? [] : event.deletePaths)
    }
    /// Resolves an entity's Firestore destination ID.
    ///
    /// - Parameters:
    ///   - kind: The canonical entity kind.
    ///   - id: Its backend UUID.
    ///   - database: The database holding mappings and source receipts.
    /// - Returns: The assigned destination, or the uppercase backend UUID when source receipts allow that fallback.
    /// - Throws: A blocked-replication error for missing or invalid mappings, or a database error.
    /// - Note: This helper does not require a mapping for profiles because user projection checks
    ///   that separately. Differing source receipt IDs block the UUID fallback.
    static func documentID(kind: ReplicationEntityKind, id: UUID, on database: any Database) async throws -> String {
        let mapping = try await FirebaseDocumentMapping.query(on: database)
            .filter(\.$kind == kind).filter(\.$entityID == id).first()
        if let mapping { return try validatedDocumentID(mapping.documentID) }
        let receipts = try await ImportRecord.query(on: database)
            .filter(\.$kind == ImportRecord.Kind(rawValue: kind.rawValue)!)
            .filter(\.$entityID == id).all()
        guard receipts.allSatisfy({ $0.externalID == id.uuidString }) else {
            throw FirebaseReplicationBlocked(code: "import_mapping_required")
        }
        return try validatedDocumentID(id.uuidString)
    }

    /// Rejects mapped identifiers that would escape their intended document path.
    private static func validatedDocumentID(_ value: String) throws -> String {
        guard validDocumentID(value) else {
            throw FirebaseReplicationBlocked(code: "invalid_document_id")
        }
        return value
    }
    /// Checks whether an ID is safe as one Firestore document-path component.
    ///
    /// - Parameter value: The proposed document ID.
    /// - Returns: Whether it satisfies the backend's document-ID restrictions.
    static func validDocumentID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1500 && !value.contains("/") && value != "." && value != ".."
            && !(value.hasPrefix("__") && value.hasSuffix("__"))
    }

    /// Reads canonical data into the existing collection or Team document shape.
    ///
    /// - Parameters:
    ///   - kind: `collection` or `user`, as wallpapers are projected through their collections.
    ///   - id: The canonical entity UUID.
    ///   - database: A consistent transaction covering the source and its relationships.
    /// - Returns: Approved collections under `Collections`, no updates for unapproved collections, or a Team document.
    /// - Important: Missing sources produce no writes. Missing mappings or display roles throw a repair condition retained by the worker.
    static func projection(kind: ReplicationEntityKind, id: UUID, on database: any Database) async throws -> FirebaseProjection {
        switch kind {
        case .collection:
            guard let collection = try await WallpaperCollection.find(id, on: database) else {
                return .init(root: "Collections/\(id.uuidString)", documents: [], childCollection: "Wallpapers")
            }
            guard collection.isApproved else {
                // This snapshot authorizes no remote action, so legacy identity
                // repair must not prevent an obsolete pending update from draining.
                let mapping = try await FirebaseDocumentMapping.query(on: database)
                    .filter(\.$kind == kind).filter(\.$entityID == id).first()
                return .init(root: "Collections/\(mapping?.documentID ?? id.uuidString)", documents: [], childCollection: "Wallpapers")
            }
            let remoteID = try await documentID(kind: kind, id: id, on: database)
            let root = "Collections/\(remoteID)"
            let memberships = try await collection.orderedWallpaperMemberships(on: database)
            let wallpapers = memberships.map(\.wallpaper)
            let ids = try wallpapers.map { try $0.requireID() }
            let mappings = ids.isEmpty ? [] : try await FirebaseDocumentMapping.query(on: database)
                .filter(\.$kind == .wallpaper).filter(\.$entityID ~~ ids).all()
            let documentIDs = Dictionary(uniqueKeysWithValues: mappings.map { ($0.entityID, $0.documentID) })
            let receipts = ids.isEmpty ? [] : try await ImportRecord.query(on: database)
                .filter(\.$kind == .wallpaper).filter(\.$entityID ~~ ids).all()
            guard receipts.allSatisfy({ documentIDs[$0.entityID] != nil || $0.externalID == $0.entityID.uuidString }) else {
                throw FirebaseReplicationBlocked(code: "import_mapping_required")
            }
            var seenArtists = Set<UUID>()
            let artists = try wallpapers.flatMap(\.artists).filter { try seenArtists.insert($0.requireID()).inserted }
            var fields = commonFields(name: collection.name, aiUse: collection.aiUse, tags: collection.tags,
                                      updatedAt: collection.lastUpdateDate, artists: artists)
            fields["is_exclusive"] = .boolean(collection.isExclusive)
            fields["description"] = .string(collection.collectionDescription ?? "")
            fields["advent_of_wallpaper_details"] = .null
            if let details = collection.adventOfWallpaperDetails.toDTO() {
                fields["advent_of_wallpaper_details"] = .init(mapValue: .init(fields: [
                    "year": .integer(details.year), "day": .integer(details.day)
                ]))
            }
            if let size = collection.collectionWallpaperSize.toDTO() {
                fields["collection_wallpaper_size"] = .init(mapValue: .init(fields: [
                    "Width": .init(doubleValue: size.width),
                    "Height": .init(doubleValue: size.height)
                ]))
            }
            var documents = [MirrorDocument(name: root, fields: fields)]
            for membership in memberships {
                let wallpaper = membership.wallpaper
                let id = try wallpaper.requireID()
                let wallpaperID = try validatedDocumentID(documentIDs[id] ?? id.uuidString)
                let wallpaperArtists = wallpaper.artists
                var fields = commonFields(name: wallpaper.name, aiUse: wallpaper.aiUse, tags: wallpaper.tags,
                                          updatedAt: wallpaper.lastUpdateDate, artists: wallpaperArtists)
                let artistKeywords = wallpaperArtists.flatMap {
                    $0.name.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
                }
                var seenKeywords = Set(wallpaper.keywords)
                fields["keywords"] = .strings(wallpaper.keywords + artistKeywords.filter { seenKeywords.insert($0).inserted })
                fields["image_url"] = .string(wallpaper.imageURL.absoluteString)
                fields["proxy_image_url"] = .string(wallpaper.proxyImageURL.absoluteString)
                fields["order"] = .integer(membership.order)
                documents.append(.init(name: "\(root)/Wallpapers/\(wallpaperID)", fields: fields))
            }
            return .init(root: root, documents: documents, childCollection: "Wallpapers")
        case .user:
            guard let user = try await User.find(id, on: database) else {
                return .init(root: "Team/\(id.uuidString)", documents: [], childCollection: nil)
            }
            guard let mapping = try await FirebaseDocumentMapping.query(on: database)
                .filter(\.$kind == .user).filter(\.$entityID == id).first() else {
                throw FirebaseReplicationBlocked(code: "team_mapping_required")
            }
            let root = "Team/\(try validatedDocumentID(mapping.documentID))"
            guard let displayRole = user.primaryRole ?? user.roles.first ?? (user.isTeamMember ? nil : .artist) else {
                throw FirebaseReplicationBlocked(code: "public_role_required")
            }
            var fields: [String: MirrorValue] = [
                "vapor_replication": .boolean(true),
                "name": .string(user.name), "cf_profile_image_url": .string(user.imageURL.absoluteString),
                "color": .string(user.color), "roles": .strings(user.roles.map(\.rawValue)),
                "primary_role": .string(displayRole.rawValue),
                "is_team_member": .boolean(user.isTeamMember),
                "is_verified_artist": .boolean(user.isVerifiedArtist),
                "short_description": .string(user.shortDescription ?? ""),
                "long_description": .string(user.longDescription ?? ""),
                "order": .integer(user.isTeamMember ? (user.order ?? 0) : -1)
            ]
            // Include every managed leaf, even when cleared, while leaving unknown siblings outside the mask.
            let socials: [String: String?] = [
                "facebook": user.socials.facebook,
                "twitter": user.socials.twitter,
                "linkedin": user.socials.linkedin,
                "instagram": user.socials.instagram,
                "bluesky": user.socials.bluesky,
                "github": user.socials.github,
                "mastodon": user.socials.mastodon,
                "website": user.socials.website,
                "youtube": user.socials.youtube,
                "kofi": user.socials.kofi,
                "patreon": user.socials.patreon,
                "buymeacoffee": user.socials.buymeacoffee,
                "paypal": user.socials.paypal,
                "venmo": user.socials.venmo,
                "cashapp": user.socials.cashapp
            ]
            fields["socials"] = .init(mapValue: .init(fields: socials.mapValues { $0.map(MirrorValue.string) ?? .null }))
            return .init(root: root, documents: [.init(name: root, fields: fields)], childCollection: nil)
        case .wallpaper:
            throw Abort(.internalServerError, reason: "Wallpapers are replicated through their collections")
        }
    }
    /// Builds the shared legacy catalog fields, including credited artist names and update time.
    private static func commonFields(name: String, aiUse: String, tags: [String], updatedAt: Date?,
                                     artists: [User]) -> [String: MirrorValue] {
        ["vapor_replication": .boolean(true),
         "name": .string(name), "ai_use": .string(aiUse), "tags": .strings(tags),
         "updated_at": updatedAt.map(MirrorValue.timestamp) ?? .null, "artist": .strings(artists.sorted { $0.id!.uuidString < $1.id!.uuidString }.map(\.name))]
    }
}
