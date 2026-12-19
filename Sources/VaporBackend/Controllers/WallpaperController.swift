import Vapor
import Fluent

/// Serves public wallpapers and authenticated creation, edits, credit withdrawal, and deletion.
struct WallpaperController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let wallpapers = routes.grouped("wallpapers")
        let authenticated = wallpapers.grouped(Authenticator())
        
        wallpapers.get(use: index)
        wallpapers.get("search", use: search)
        wallpapers.get("discover", use: discover)
        authenticated.on(.POST, body: .collect(maxSize: "20mb"), use: create)
        authenticated.group("url") { url in
            url.post(use: createWithURL)
            url.put(":wallpaperID", use: updateWithURL)
        }
        wallpapers.group(":wallpaperID") { wallpaper in
            wallpaper.get(use: get)
            
            let authenticated = wallpaper.grouped(Authenticator())
            authenticated.on(.PUT, body: .collect(maxSize: "20mb"), use: update)
            authenticated.delete(use: delete)
            authenticated.delete("credit", use: withdrawCredit)
        }
    }

    /// GET /v1/wallpapers Retrieves a paginated list of publicly visible wallpapers.
    ///
    /// Results are sorted by most recent update descending, then UUID ascending.
    ///
    /// ## Query Parameters
    /// - `page` (optional): Page number for pagination, defaulting to 1.
    /// - `per` (optional): Number of items per page, defaulting to 10.
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing query parameters.
    /// - Returns: A Vapor `Page` of ``WallpaperDTOV1`` objects containing artists and approved collection associations.
    /// - Note: Public records, relationships, and pagination metadata share a five-minute cache entry.
    func index(req: Request) async throws -> Page<WallpaperDTOV1> {
        let pagination = try req.publicReadPagination()
        let records = try await req.application.publicDatabaseReadCache.wallpaperPages.read(.index(pagination)) {
            try await req.db.transaction { db in
                try await DatabaseRows.beginSnapshot(on: db, readOnly: true)
                let page = try await Wallpaper.query(on: db)
                    .publiclyVisible()
                    .sort(\.$lastUpdateDate, .descending)
                    .sort(\.$id)
                    .paginate(pagination.request)
                return try await PublicWallpaperPageRecords(page, on: db)
            }
        }
        return records.toDTOPage()
    }

    /// GET /v1/wallpapers/discover Reuses a random public sample for up to five minutes.
    ///
    /// Each wallpaper appears at most once even when it belongs to multiple collections.
    ///
    /// - Parameter req: The public request, without pagination or filters.
    /// - Returns: Up to 20 distinct ``WallpaperDTOV1`` objects in random display order, with artists and
    ///   approved collection summaries. An empty catalog returns an empty array.
    /// - Note: Each server process keeps its sample until expiry or a catalog write.
    /// - Throws: A database or missing model-ID error.
    func discover(req: Request) async throws -> [WallpaperDTOV1] {
        let records = try await req.application.publicDatabaseReadCache.discovery.read(.sample) {
            try await req.db.transaction { db in
                try await DatabaseRows.beginSnapshot(on: db, readOnly: true)
                let wallpapers = try await Wallpaper.query(on: db)
                    .publiclyVisible().sortRandomly().limit(20).all()
                    .map(PublicWallpaperRecord.init)
                return try await WallpaperSearch.resultRecords(wallpapers, on: db)
            }
        }
        return records.toDTOs()
    }

    /// GET /v1/wallpapers/search Searches public wallpapers by tags, keywords, vision tags, artist name, and approved collection name.
    ///
    /// Splits `q` into lowercase letter and number tokens of at least two characters. Every usable token must match,
    /// and a query with no usable tokens returns 400. Results are sorted by most recent update descending, then UUID ascending.
    ///
    /// ## Query Parameters
    /// - `q`: Search text containing at least one usable letter or number token.
    /// - `page` (optional): Page number.
    /// - `per` (optional): Results per page, clamped to 1–100.
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing query parameters.
    /// - Returns: A Vapor `Page` of matching ``WallpaperDTOV1`` objects.
    /// - Note: Public records, relationships, and pagination metadata share a five-minute cache entry.
    func search(req: Request) async throws -> Page<WallpaperDTOV1> {
        let searchTokens = try WallpaperSearch.validatedTokens(from: req.query.get(String.self, at: "q"))
        let pagination = try req.publicReadPagination(maximumPer: 100)
        let key = PublicWallpaperPageKey.search(tokens: searchTokens.sorted(), pagination: pagination)
        let records = try await req.application.publicDatabaseReadCache.wallpaperPages.read(key) {
            try await req.db.transaction { db in
                try await DatabaseRows.beginSnapshot(on: db, readOnly: true)
                let page = try await WallpaperSearch.page(tokens: searchTokens, request: pagination.request, on: db)
                return try await PublicWallpaperPageRecords(page, on: db)
            }
        }
        return records.toDTOPage()
    }

    /// GET /v1/wallpapers/:wallpaperID Retrieves a publicly visible wallpaper by ID
    ///
    /// ## Path Parameters
    /// - `wallpaperID`: The unique identifier of the wallpaper
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing the wallpaper ID parameter
    /// - Returns: ``WallpaperDTOV1`` containing artists and approved collection associations
    /// - Throws: HTTP 404 if missing or absent from approved collections.
    func get(req: Request) async throws -> WallpaperDTOV1 {
        let id = try req.publicReadID("wallpaperID")
        let wallpaper = try await req.application.publicDatabaseReadCache.wallpapers.read(id) {
            try await req.db.transaction { db in
                try await DatabaseRows.beginSnapshot(on: db, readOnly: true)
                guard let model = try await Wallpaper.query(on: db).publiclyVisible()
                    .filter(\.$id == id).first() else { throw Abort(.notFound, reason: "Wallpaper not found") }
                return try await PublicWallpaperDetailRecords(model, on: db)
            }
        }
        return wallpaper.toDTO()
    }

    /// POST /v1/wallpapers or /v1/collections/:collectionID/wallpapers Creates a wallpaper with a raw image upload.
    ///
    /// ```sh
    /// curl --request POST \
    ///   'https://api.radiancewallpapers.com/v1/wallpapers?name=Sunset&artistIDs=33333333-3333-3333-3333-333333333333' \
    ///   --header "Authorization: Bearer $RADIANCE_TOKEN" \
    ///   --header 'Content-Type: application/octet-stream' \
    ///   --data-binary @sunset.png
    /// ```
    ///
    /// ## Request Body
    /// Raw image data (max 20 MB) in the request body.
    ///
    /// ## Query Parameters
    /// ### Required Fields
    /// - `name`: Wallpaper name containing non-whitespace text. Empty or whitespace-only values return 400, and valid names keep their supplied formatting.
    /// - `artistIDs`: Comma-separated artist UUIDs (at least one artist required).
    ///
    /// ### Optional Fields
    /// - `aiUse`: AI usage information, defaulting to `"none"`.
    /// - `tags`: Comma-separated tags.
    /// - `keywords`: Comma-separated keywords.
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing image data and query parameters.
    /// - Returns: The newly created ``WallpaperDTOV1``.
    /// - Important: Standalone work can credit only the caller. Nested creation requires collection ownership and artist consent, appends the wallpaper to the collection, and withdraws collection approval.
    ///   Use membership routes to set collections because `collectionIDs` is rejected here.
    func create(req: Request) async throws -> WallpaperDTOV1 {
        let user = try req.auth.require(User.self)
        try rejectMembershipInput(req)
        let query = try req.query.decode(WallpaperCreateQueryV1.self)
        let name = try CatalogName.validate(query.name)
        let collectionIDs = try await creationCollections(req, user: user, on: req.db)
        try await CatalogAccess.validateArtists(query.parsedArtistIDs, user: user, collectionIDs: collectionIDs, on: req.db)
        guard let data = req.body.data else { throw Abort(.badRequest) }
        let image = try await UploadAssets.upload(req: req, file: File(data: data, filename: "uploaded_image"))
        guard let url = image.publicVariant, let proxy = image.thumbnailVariant else { throw Abort(.badGateway) }
        let wallpaper = WallpaperCreateWithURLDTOV1(
            name: name,
            imageURL: url,
            proxyImageURL: proxy,
            aiUse: query.aiUse,
            tags: query.parsedTags,
            keywords: query.parsedKeywords,
            artistIDs: query.parsedArtistIDs
        )
        return try await createModel(req, user: user, data: wallpaper)
    }

    /// POST /v1/wallpapers/url or /v1/collections/:collectionID/wallpapers/url Creates a wallpaper using image URLs.
    ///
    /// ## Request Body
    /// A ``WallpaperCreateWithURLDTOV1`` object containing wallpaper information and image URLs:
    ///
    /// ```json
    /// {
    ///   "name":"Sunset",
    ///   "imageURL":"https://example.com/sunset.png",
    ///   "proxyImageURL":"https://example.com/sunset-thumbnail.png",
    ///   "artistIDs":["33333333-3333-3333-3333-333333333333"]
    /// }
    /// ```
    ///
    /// ### Required Fields
    /// - `name`: Wallpaper name containing non-whitespace text. Empty or whitespace-only values return 400, and valid names keep their supplied formatting.
    /// - `imageURL`: URL to the existing image.
    /// - `proxyImageURL`: URL to the existing thumbnail or proxy image.
    /// - `artistIDs`: Array of artist UUIDs (at least one artist required).
    ///
    /// ### Optional Fields
    /// - `aiUse`: AI usage information, defaulting to `"none"`.
    /// - `tags`: Array of tags, defaulting to an empty array.
    /// - `keywords`: Array of keywords, defaulting to an empty array.
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing the wallpaper data.
    /// - Returns: The newly created ``WallpaperDTOV1``.
    /// - Important: Both image URLs must use HTTPS. Standalone work can credit only the caller.
    ///   Nested creation requires collection ownership and artist consent, appends the wallpaper to the collection, and withdraws collection approval. Any `collectionIDs` field (including `null` or an empty array) is rejected.
    func createWithURL(req: Request) async throws -> WallpaperDTOV1 {
        let user = try req.auth.require(User.self)
        try rejectMembershipInput(req, jsonBody: true)
        let wallpaperData = try req.content.decode(WallpaperCreateWithURLDTOV1.self)
        return try await createModel(req, user: user, data: wallpaperData)
    }

    private func createModel(_ req: Request, user: User, data: WallpaperCreateWithURLDTOV1) async throws -> WallpaperDTOV1 {
        let name = try CatalogName.validate(data.name)
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            if let id = req.parameters.get("collectionID", as: UUID.self) {
                try await DatabaseRows.lock(WallpaperCollection.self, id: id, on: db)
            }
            let collectionIDs = try await creationCollections(req, user: user, on: db)
            try await CatalogAccess.validateArtists(data.artistIDs, user: user, collectionIDs: collectionIDs, on: db)
            try await UploadAssets.validate([data.imageURL, data.proxyImageURL], ownerID: user.requireID(), on: db)
            let wall = Wallpaper(
                name: name,
                imageURL: data.imageURL,
                proxyImageURL: data.proxyImageURL,
                aiUse: data.aiUse ?? "none",
                tags: data.tags ?? [],
                keywords: data.keywords ?? []
            )
            wall.ownerID = try user.requireID()
            try await wall.create(on: db)
            for id in Set(data.artistIDs) {
                guard let artist = try await User.find(id, on: db) else { throw Abort(.notFound) }
                try await wall.$artists.attach(artist, on: db)
            }
            for id in collectionIDs {
                guard let collection = try await WallpaperCollection.find(id, on: db) else { throw Abort(.notFound) }
                try await CatalogAccess.invalidate(collection, on: db)
                try await collection.appendWallpaper(wall, on: db)
                try await ModerationEvent(collectionID: id, actorID: Authorization.actor(for: req).requireID(),
                                          action: .wallpaperLinked, reason: wall.requireID().uuidString).create(on: db)
            }
            return try await wall.toDTO(on: db)
        }
    }

    /// PUT /v1/wallpapers/:wallpaperID Updates an existing wallpaper
    ///
    /// ## Path Parameters
    /// - `wallpaperID`: The unique identifier of the wallpaper to update
    ///
    /// ## Request Body
    /// Raw image data (max 20MB) in the request body (only if replacing image)
    ///
    /// ## Query Parameters
    /// ### Optional Fields
    /// - `name`: New wallpaper name containing non-whitespace text, preserving the current name when omitted
    /// - `aiUse`: New AI usage information
    /// - `tags`: New comma-separated tags
    /// - `keywords`: New comma-separated keywords
    /// - `artistIDs`: New comma-separated artist UUIDs
    /// - `replaceImage`: Boolean to indicate if image should be replaced
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing update parameters and optional image data
    /// - Returns: ``WallpaperDTOV1`` object for the updated wallpaper
    /// - Important: Owners may add consented artist credit but cannot remove existing credit.
    ///   Non-owner moderators must omit `artistIDs`, even when the IDs are unchanged. Empty or whitespace-only `name` values return 400, and valid names keep their supplied formatting. `collectionIDs` is rejected. Saving an update withdraws approval from every linked collection.
    func update(req: Request) async throws -> WallpaperDTOV1 {
        let user = try req.auth.require(User.self)
        try rejectMembershipInput(req)
        let query = try req.query.decode(WallpaperUpdateQueryV1.self)
        let name = try query.name.map { try CatalogName.validate($0) }
        guard let wall = try await Wallpaper.find(req.parameters.get("wallpaperID"), on: req.db) else { throw Abort(.notFound) }
        if !user.isModerator { try CatalogAccess.requireOwner(wall.ownerID, user: user) }
        var url: URL?, proxy: URL?
        if query.replaceImage == true {
            guard let data = req.body.data else { throw Abort(.badRequest) }
            let image = try await UploadAssets.upload(req: req, file: File(data: data, filename: "replaced_image"))
            guard let publicURL = image.publicVariant, let thumbnail = image.thumbnailVariant else { throw Abort(.badGateway) }
            url = publicURL
            proxy = thumbnail
        }
        let wallpaper = WallpaperUpdateWithURLDTOV1(
            name: name,
            imageURL: url,
            proxyImageURL: proxy,
            aiUse: query.aiUse,
            tags: query.parsedTags,
            keywords: query.parsedKeywords,
            artistIDs: query.parsedArtistIDs
        )
        return try await updateModel(req, user: user, data: wallpaper)
    }

    /// PUT /v1/wallpapers/url/:wallpaperID updates an existing wallpaper using image URLs
    ///
    /// ## Path Parameters
    /// - `wallpaperID`: The unique identifier of the wallpaper to update
    ///
    /// ## Request Body
    /// A ``WallpaperUpdateWithURLDTOV1`` object containing wallpaper information and image URLs
    ///
    /// ### Optional Fields
    /// - `name`: New wallpaper name containing non-whitespace text, preserving the current name when omitted or null
    /// - `imageURL`: New URL to the existing image
    /// - `proxyImageURL`: New URL to the existing thumbnail/proxy image
    /// - `artistIDs`: The artist UUIDs to credit, retaining existing credits and requiring consent for additions.
    /// - `aiUse`: The new AI usage information, keeping the current value when omitted or null.
    /// - `tags`: The new tags, keeping the current tags when omitted or null.
    /// - `keywords`: The new keywords, keeping the current keywords when omitted or null.
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing the wallpaper data
    /// - Returns: ``WallpaperDTOV1`` object for the updated wallpaper
    /// - Important: Provide both HTTPS URLs to replace an image, as a single URL is ignored.
    ///   Non-owner moderators must omit `artistIDs`, even when the IDs are unchanged. Empty or whitespace-only `name` values return 400, and valid names keep their supplied formatting. Any `collectionIDs` field (including `null` or an empty array) is rejected. Saving an update withdraws approval from every linked collection.
    func updateWithURL(req: Request) async throws -> WallpaperDTOV1 {
        try rejectMembershipInput(req, jsonBody: true)
        return try await updateModel(req, user: req.auth.require(User.self), data: req.content.decode(WallpaperUpdateWithURLDTOV1.self))
    }

    private func updateModel(_ req: Request, user: User, data: WallpaperUpdateWithURLDTOV1) async throws -> WallpaperDTOV1 {
        let name = try data.name.map { try CatalogName.validate($0) }
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            let wall = try await CatalogAccess.lockWallpaper(
                id: req.parameters.require("wallpaperID", as: UUID.self), on: db)
            let isOwner = wall.ownerID == (try user.requireID())
            if !isOwner {
                guard user.isModerator, data.artistIDs == nil else { throw Abort(.forbidden) }
            }
            if let ids = data.artistIDs {
                let current = try await wall.$artists.get(on: db).map { try $0.requireID() }
                guard Set(current).isSubset(of: Set(ids)) else { throw Abort(.forbidden, reason: "Artists must withdraw their own credit") }
                let collectionIDs = try await wall.$collections.get(on: db).map { try $0.requireID() }
                try await CatalogAccess.validateArtists(ids, user: user, collectionIDs: collectionIDs, on: db)
                for id in Set(ids).subtracting(current) {
                    guard let artist = try await User.find(id, on: db) else { throw Abort(.notFound) }
                    try await wall.$artists.attach(artist, on: db)
                }
            }
            if let name { wall.name = name }
            if let ai = data.aiUse { wall.aiUse = ai }
            if let tags = data.tags { wall.tags = tags }
            if let keywords = data.keywords { wall.keywords = keywords }
            if let url = data.imageURL, let proxy = data.proxyImageURL {
                try await UploadAssets.validate([url, proxy], ownerID: user.requireID(), existingURLs: [wall.imageURL, wall.proxyImageURL], on: db)
                // Keep the vision tags when the thumbnail is unchanged, but request new tags for a replacement.
                if proxy != wall.proxyImageURL { wall.visionTags = nil }
                wall.imageURL = url
                wall.proxyImageURL = proxy
            }
            try await wall.save(on: db)
            for collection in try await wall.$collections.get(on: db) {
                try await CatalogAccess.invalidate(collection, on: db)
                try await ModerationEvent(
                    collectionID: collection.requireID(),
                    actorID: Authorization.actor(for: req).requireID(),
                    action: .wallpaperEdited
                ).create(on: db)
            }
            return try await wall.toDTO(on: db)
        }
    }

    /// Creation can be scoped to one collection through its nested route.
    private func creationCollections(_ req: Request, user: User, on db: any Database) async throws -> [UUID] {
        guard req.parameters.get("collectionID") != nil else { return [] }
        let id = try req.parameters.require("collectionID", as: UUID.self)
        guard let collection = try await WallpaperCollection.find(id, on: db) else { throw Abort(.notFound) }
        try CatalogAccess.requireOwner(collection.ownerID, user: user)
        return [id]
    }

    /// Reject membership changes here because they belong to the collection routes.
    private func rejectMembershipInput(_ req: Request, jsonBody: Bool = false) throws {
        let queryHasMembership = try req.query.get(String?.self, at: "collectionIDs") != nil
        let bodyHasMembership = jsonBody ? try req.content.decode(MembershipInput.self).containsCollectionIDs : false
        guard !queryHasMembership, !bodyHasMembership else {
            throw Abort(.badRequest, reason: "Manage wallpaper links through /v1/collections/:collectionID/wallpapers/:wallpaperID")
        }
    }

    private struct MembershipInput: Decodable {
        let containsCollectionIDs: Bool
        enum CodingKeys: String, CodingKey { case collectionIDs }
        init(from decoder: any Decoder) throws {
            containsCollectionIDs = try decoder.container(keyedBy: CodingKeys.self).contains(.collectionIDs)
        }
    }

    /// DELETE /v1/wallpapers/:wallpaperID/credit Withdraws the authenticated artist's credit.
    ///
    /// ## Path Parameters
    /// - `wallpaperID`: The backend UUID of the wallpaper credit to remove.
    ///
    /// - Parameter req: An authenticated request from a credited artist, with no body required.
    /// - Returns: HTTP 204 No Content.
    /// - Important: The wallpaper and any draft or rejected review states are kept, but affected collections lose approval.
    ///   Credit permission for those collections is removed while edit and submit permissions remain.
    func withdrawCredit(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            let wall = try await CatalogAccess.lockWallpaper(
                id: req.parameters.require("wallpaperID", as: UUID.self), on: db)
            let artists = try await wall.$artists.get(on: db)
            guard artists.contains(where: { $0.id == user.id }) else { throw Abort(.forbidden) }
            // Withdrawal also removes ongoing credit consent, so re-attribution needs a new acceptance.
            let collectionIDs = try await wall.$collections.get(on: db).map { try $0.requireID() }
            let grants = try await CollaborationGrant.query(on: db)
                .filter(\.$inviteeID == user.requireID())
                .filter(\.$collectionID ~~ collectionIDs)
                .filter(\.$revokedAt == nil).filter(\.$acceptedAt != nil).all()
            for grant in grants where grant.permissions.contains(.credit) {
                grant.permissions.removeAll { $0 == .credit }
                if grant.permissions.isEmpty { grant.revokedAt = .now }
                try await grant.save(on: db)
            }
            try await wall.$artists.detach(user, on: db)
            try await wall.save(on: db)
            for collection in try await wall.$collections.get(on: db) {
                try await CatalogAccess.invalidate(collection, on: db)
                try await ModerationEvent(
                    collectionID: collection.requireID(),
                    actorID: Authorization.actor(for: req).requireID(),
                    action: .creditWithdrawn
                ).create(on: db)
            }
            return .noContent
        }
    }

    /// DELETE /v1/wallpapers/:wallpaperID Deletes an owned wallpaper
    ///
    /// ## Path Parameters
    /// - `wallpaperID`: The unique identifier of the wallpaper to delete
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing the wallpaper ID parameter
    /// - Returns: HTTP 204 No Content on successful deletion
    ///
    /// - Important: The caller must own the wallpaper and every linked collection, including when acting as a moderator.
    ///   Other artists must withdraw credit first or deletion returns 409. Collections and image bytes are retained.
    func delete(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            let wall = try await CatalogAccess.lockWallpaper(
                id: req.parameters.require("wallpaperID", as: UUID.self), on: db)
            try CatalogAccess.requireOwner(wall.ownerID, user: user)
            let artists = try await wall.$artists.get(on: db)
            guard artists.allSatisfy({ $0.id == user.id }) else { throw Abort(.conflict, reason: "Other artists must withdraw their credit before the owner can delete shared work") }
            let collections = try await wall.$collections.get(on: db)
            for collection in collections { try CatalogAccess.requireOwner(collection.ownerID, user: user) }
            let deletions = try await FirebaseReplication.captureDeletion(kind: .wallpaper, id: wall.requireID(), on: db)
            try await wall.$collections.detachAll(on: db)
            try await wall.$artists.detachAll(on: db)
            try await wall.delete(on: db)
            try await FirebaseReplication.enqueueDeletion(deletions, on: db)
            for collection in collections { try await CatalogAccess.invalidate(collection, on: db) }
            // Retain image bytes: external deletion must not race references or transaction rollback.
            return .noContent
        }
    }
}
