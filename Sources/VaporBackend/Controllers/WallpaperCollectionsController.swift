import Fluent
import Vapor

/// Serves collection discovery, owner/editor changes, review, and wallpaper membership.
struct WallpaperCollectionsController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let collections = routes.grouped("collections")
        let authenticated = collections.grouped(Authenticator())

        collections.get(use: self.index)
        authenticated.post(use: self.create)

        authenticated.get("queue", use: self.getQueue)
        authenticated.get("mine", use: self.mine)
        authenticated.post(":collectionID", "approve", use: self.approve)
        authenticated.post(":collectionID", "reject", use: self.reject)
        authenticated.post(":collectionID", "submit", use: self.submit)

        collections.group(":collectionID") { collection in
            let authenticated = collection.grouped(Authenticator())

            collection.get(use: self.get)
            authenticated.put(use: self.update)
            authenticated.delete(use: self.delete)
            authenticated.get("history", use: self.history)
            authenticated.get("manage", use: self.manage)
            authenticated.group("wallpapers") { wallpapers in
                wallpapers.on(.POST, body: .collect(maxSize: "20mb"), use: self.createWallpaper)
                wallpapers.post("url", use: self.createWallpaperWithURL)
                wallpapers.put("order", use: self.reorderWallpapers)
                wallpapers.put(":wallpaperID", use: self.linkWallpaper)
                wallpapers.delete(":wallpaperID", use: self.unlinkWallpaper)
            }
        }
    }

    /// GET /v1/collections Retrieves approved wallpaper collections.
    ///
    /// ## Query Parameters
    /// - `page` (optional): Page number for pagination, defaulting to 1.
    /// - `per` (optional): Number of items per page, defaulting to 10.
    /// - `tag`, `artistName` (optional): Exact, case-insensitive tag or credited artist name.
    /// - `adventYear` (optional): Positive Advent metadata year. Filters combine with AND.
    /// - `sort` (optional): `createdAt` (default) or `lastUpdateDate`, both sorted descending with ascending UUID tie-breaking.
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing query parameters.
    /// - Returns: A Vapor `Page` of ``WallpaperCollectionDTOV1`` objects with associated artists and wallpapers loaded.
    /// - Note: Public records, relationships, and pagination metadata share a five-minute cache entry.
    func index(req: Request) async throws -> Page<WallpaperCollectionDTOV1> {
        let parameters = try req.query.decode(WallpaperCollectionQueryDTOV1.self)
        let pagination = try req.publicReadPagination()
        let key = PublicCollectionPageKey.index(PublicCollectionFilters(parameters), pagination)
        let page = try await req.application.publicDatabaseReadCache.collectionPages.read(key) {
            try await req.db.transaction { db in
                try await DatabaseRows.beginSnapshot(on: db, readOnly: true)
                let query = WallpaperCollection.query(on: db).filter(\.$isApproved == true)
                try await applyFilters(parameters, to: query)
                switch parameters.sort ?? .createdAt {
                case .createdAt:
                    query.sort(\.$createdAt, .descending)
                case .lastUpdateDate:
                    query.sort(\.$lastUpdateDate, .descending)
                }
                let models = try await query.sort(\.$id, .ascending).paginate(pagination.request)
                return try await PublicCollectionPageRecords(models, on: db)
            }
        }
        return page.toDTOPage()
    }

    private func applyFilters(_ filters: WallpaperCollectionQueryDTOV1, to query: QueryBuilder<WallpaperCollection>) async throws {
        let tag = filters.tag
        let artistName = filters.artistName
        if let adventYear = filters.adventYear {
            query.filter(\.$adventOfWallpaperDetails.$year == adventYear)
                .filter(\.$adventOfWallpaperDetails.$day != nil)
        }
        guard tag != nil || artistName != nil else { return }

        // Project only matching inputs: legacy tags need parsing, and names are case-insensitive.
        let candidates = query.copy().field(\.$id)
        if tag != nil {
            candidates.field(\.$storedTags).field(\.$tagsString)
        }
        if artistName != nil {
            candidates.join(WallpaperCollectionWallpaperPivot.self,
                            on: \WallpaperCollection.$id == \WallpaperCollectionWallpaperPivot.$wallpaperCollection.$id)
                .join(WallpaperArtistPivot.self,
                      on: \WallpaperCollectionWallpaperPivot.$wallpaper.$id == \WallpaperArtistPivot.$wallpaper.$id)
                .join(User.self, on: \WallpaperArtistPivot.$artist.$id == \User.$id)
                .field(User.self, \.$name)
        }
        var ids: Set<UUID> = []
        for collection in try await candidates.unique().all() {
            if let tag, !collection.tags.contains(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(tag) == .orderedSame
            }) { continue }
            if let artistName {
                let artist = try collection.joined(User.self)
                guard artist.name.caseInsensitiveCompare(artistName) == .orderedSame else { continue }
            }
            ids.insert(try collection.requireID())
        }
        // Keep joins out of the paginated query so multiple credits cannot duplicate its rows/count.
        query.filter(\.$id ~~ Array(ids))
    }

    /// GET /v1/collections/:collectionID Retrieves an approved collection by ID
    ///
    /// ## Path Parameters
    /// - `collectionID`: The unique identifier of the collection
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing the collection ID parameter
    /// - Returns: ``WallpaperCollectionDTOV1`` object containing collection information with associated wallpapers and artists loaded
    @Sendable
    func get(req: Request) async throws -> WallpaperCollectionDTOV1 {
        let id = try req.publicReadID("collectionID")
        let collection = try await req.application.publicDatabaseReadCache.collections.read(id) {
            try await req.db.transaction { db in
                try await DatabaseRows.beginSnapshot(on: db, readOnly: true)
                guard let model = try await WallpaperCollection.query(on: db)
                    .filter(\.$id == id).filter(\.$isApproved == true).first() else { throw Abort(.notFound) }
                return try await PublicCollectionDetailRecords(model, on: db)
            }
        }
        return collection.toDTO()
    }

    /// GET /v1/collections/mine Lists collections owned by the authenticated user.
    ///
    /// - Parameter req: The authenticated request.
    /// - Returns: Owned ``WallpaperCollectionDTOV1`` objects, including unpublished submissions.
    func mine(req: Request) async throws -> [WallpaperCollectionDTOV1] {
        let user = try req.auth.require(User.self)
        return try await WallpaperCollection.query(on: req.db).filter(\.$ownerID == user.requireID())
            .all().asyncMap { try await $0.toDTO(for: req.db) }
    }

    /// POST /v1/collections Creates an empty draft or submits a nonempty collection, automatically approving verified artists.
    ///
    /// Initial creation preserves the supplied `wallpapers` array order and can reuse existing owned wallpaper IDs
    /// or create new records from wallpaper DTOs.
    ///
    /// ## Request Body
    /// A ``WallpaperCollectionDTOV1`` object containing collection information and optional wallpapers:
    /// - `name`, `isExclusive`, `artists`: Required JSON fields. `name` must contain non-whitespace text (valid names keep their supplied formatting), and artist attribution is derived from the saved wallpapers.
    /// - `description` (optional): Collection text, preserved verbatim.
    /// - `collectionWallpaperSize` (optional): Layout size with numeric `width` and `height`.
    /// - `adventOfWallpaperDetails` (optional): Collection Advent year and day.
    /// - `shouldSendPublicationNotification` (optional): Whether to announce publication, defaulting to true when omitted or null.
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing the collection data.
    /// - Returns: The newly created ``WallpaperCollectionDTOV1`` with associated wallpapers and artists loaded.
    @Sendable
    func create(req: Request) async throws -> WallpaperCollectionDTOV1 {
        let user = try req.auth.require(User.self)
        let dto = try req.content.decode(WallpaperCollectionDTOV1.self)
        let submitted = try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard let user = try await User.find(user.id, on: db) else { throw Abort(.unauthorized) }
            let collection = try dto.toModel()
            if let id = dto.id, try await WallpaperCollection.find(id, on: db) != nil {
                throw Abort(.conflict, reason: "This collection already exists")
            }
            collection.ownerID = try user.requireID()
            collection.isApproved = false
            collection.reviewState = .pending
            try await collection.create(on: db)
            try await attachInitialWallpapers(dto.wallpapers ?? [], collection: collection, user: user, on: db)
            try await submitCollection(collection, user: user, actor: Authorization.actor(for: req), action: .submitted, on: db)
            let dto = try await collection.toDTO(for: db)
            try await DiscordPublicationNotifier.enqueue(dto, app: req.application, on: db)
            return dto
        }
        DiscordModerationNotifier.notify(submitted, submitter: user, resubmitted: false, req: req)
        return submitted
    }

    /// PUT /v1/collections/:collectionID Updates an existing wallpaper collection's metadata.
    ///
    /// This route is not a general partial update and requires `name`, `isExclusive`, and `artists` on every request.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The unique identifier of the collection to update.
    ///
    /// ## Request Body
    /// A ``WallpaperCollectionDTOV1`` object containing updated collection metadata.
    ///
    /// ### Required Fields
    /// - `name`: The new collection name, which must contain non-whitespace text. Empty or whitespace-only names return 400, and valid names keep their supplied formatting.
    /// - `isExclusive`: The new exclusivity status.
    /// - `artists`: A required JSON field, though saved wallpapers determine collection attribution.
    ///
    /// ### Optional Fields
    /// - `isApproved`: Moderators can pass `false` to unpublish, while omitting the field or passing `null` or `true` preserves publication. Passing `true` cannot approve an unpublished collection.
    /// - `aiUse`: The new AI usage information.
    /// - `tags`: The new array of tags.
    /// - `description`: The new collection text, preserved when omitted or `null` and cleared by passing `""`.
    /// - `collectionWallpaperSize`: The new layout size, keeping the current size when omitted or `null`.
    /// - `adventOfWallpaperDetails`: Controls Advent metadata:
    ///
    /// | Value | Effect |
    /// | --- | --- |
    /// | Omitted | Preserve saved metadata |
    /// | `null` | Clear saved metadata |
    /// | `{"year":2026,"day":7}` | Replace it after validation |
    ///
    /// - `shouldSendPublicationNotification`: Whether to announce publication, keeping the current preference when omitted or `null`.
    ///   Changing the saved preference on a published collection returns 409, even when unpublishing, while resending the saved value is allowed.
    ///
    /// - Parameters:
    ///   - req: An owner, acting moderator, or accepted editor request containing the updated collection data.
    /// - Returns: The updated ``WallpaperCollectionDTOV1`` with associated wallpapers and artists loaded.
    /// - Important: Non-null `wallpapers` (including an empty array) is rejected with 400. Use the membership routes to add, remove, or reorder wallpapers.
    ///   Only acting moderators can preserve publication, while edits by anyone else withdraw approval.
    @Sendable
    func update(req: Request) async throws -> WallpaperCollectionDTOV1 {
        let user = try req.auth.require(User.self)
        let dto = try req.content.decode(WallpaperCollectionDTOV1.self)
        let name = try CatalogName.validate(dto.name)
        guard dto.wallpapers == nil else {
            throw Abort(.badRequest, reason: "Use /v1/collections/:collectionID/wallpapers/:wallpaperID to add or remove wallpapers")
        }
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard let user = try await User.find(user.id, on: db) else { throw Abort(.unauthorized) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: req.parameters.require("collectionID", as: UUID.self), on: db)
            let collection = try await find(req, on: db)
            if collection.ownerID != (try user.requireID()) {
                if !user.isModerator {
                    guard try await CollaborationAccess.canEdit(
                        userID: user.requireID(),
                        collectionID: collection.requireID(),
                        on: db
                    ) else {
                        throw Abort(.forbidden)
                    }
                }
            }
            try applyNotificationPreference(dto.shouldSendPublicationNotification, to: collection)
            let preservesPublication = user.isModerator && dto.isApproved != false
            // Capture the current published membership before editing.
            if collection.isApproved, !preservesPublication {
                try await FirebaseReplication.enqueueUnpublication(id: collection.requireID(), on: db)
                collection.isApproved = false
            }
            collection.name = name
            collection.isExclusive = dto.isExclusive
            if let value = dto.aiUse { collection.aiUse = value }
            if let value = dto.tags { collection.tags = value }
            if let value = dto.description { collection.collectionDescription = value }
            if let value = dto.collectionWallpaperSize { collection.collectionWallpaperSize = value.toFields() }
            if dto.$adventOfWallpaperDetails.isProvided {
                if let details = dto.adventOfWallpaperDetails {
                    collection.adventOfWallpaperDetails = try details.toModel()
                } else {
                    collection.adventOfWallpaperDetails.year = nil
                    collection.adventOfWallpaperDetails.day = nil
                }
            }
            if collection.ownerID != (try user.requireID()), !user.isModerator,
               try await !CollaborationAccess.canSubmit(userID: user.requireID(), collectionID: collection.requireID(), on: db) {
                collection.reviewState = .draft
            }
            try await record(collection, user: Authorization.actor(for: req), action: .edited, on: db)
            if preservesPublication {
                try await collection.save(on: db)
                try await FirebaseReplication.enqueueCollection(id: collection.requireID(), on: db)
            } else {
                try await CatalogAccess.invalidate(collection, on: db)
            }
            return try await collection.toDTO(for: db)
        }
    }

    /// DELETE /v1/collections/:collectionID Deletes a wallpaper collection
    ///
    /// ## Path Parameters
    /// - `collectionID`: The unique identifier of the collection to delete
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing the collection ID parameter
    /// - Returns: HTTP 204 No Content on successful deletion
    ///
    /// - Important: Deleting a collection retains its wallpapers and image bytes.
    @Sendable
    func delete(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: req.parameters.require("collectionID", as: UUID.self), on: db)
            let collection = try await find(req, on: db)
            try CatalogAccess.requireOwner(collection.ownerID, user: user)
            let id = try collection.requireID()
            let deletions = try await FirebaseReplication.captureDeletion(kind: .collection, id: id, on: db)
            let wallpaperIDs = try await collection.$wallpapers.get(on: db).map { try $0.requireID() }
            try await DatabaseRows.lock(Wallpaper.self, ids: wallpaperIDs, on: db)
            // Removing a container must never destroy its shared wallpapers or images.
            try await collection.$wallpapers.detachAll(on: db)
            try await record(collection, user: Authorization.actor(for: req), action: .deleted, on: db)
            try await collection.delete(on: db)
            try await FirebaseReplication.enqueueDeletion(deletions, on: db)
            return .noContent
        }
    }

    /// GET /v1/collections/queue Lists collections awaiting moderation.
    ///
    /// - Parameter req: A moderator or administrator request.
    /// - Returns: Unapproved ``WallpaperCollectionDTOV1`` objects with pending or unset review state, most recently updated first.
    @Sendable
    func getQueue(req: Request) async throws -> [WallpaperCollectionDTOV1] {
        _ = try Authorization.requireModerator(req)
        return try await WallpaperCollection.query(on: req.db).filter(\.$isApproved == false)
            .group(.or) { $0.filter(\.$reviewState == .pending).filter(\.$reviewState == nil) }
            .sort(\.$lastUpdateDate, .descending).all().asyncMap { try await $0.toDTO(for: req.db) }
    }

    /// POST /v1/collections/:collectionID/approve Approves a pending collection.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the collection to approve.
    ///
    /// ## Request Body
    /// An optional ``CollectionApprovalDTOV1`` with a `ping` flag that defaults to true.
    /// Set `ping` to false to omit the Discord role mention line.
    ///
    /// - Parameter req: A request from a moderator or administrator, with no body required.
    /// - Returns: The approved ``WallpaperCollectionDTOV1``.
    /// - Important: The collection must have an assigned owner and contain wallpapers with valid artist credit consent.
    @Sendable
    func approve(req: Request) async throws -> WallpaperCollectionDTOV1 {
        let user = try Authorization.requireModerator(req)
        let ping = try (req.body.data?.readableBytes ?? 0) > 0
            ? req.content.decode(CollectionApprovalDTOV1.self).ping ?? true : true
        let published = try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: req.parameters.require("collectionID", as: UUID.self), on: db)
            let collection = try await find(req, on: db)
            guard !collection.isApproved, collection.reviewState == nil || collection.reviewState == .pending else { throw Abort(.conflict, reason: "Collection is not pending review") }
            try await publish(collection, actor: Authorization.actor(for: req), on: db)
            try await FirebaseReplication.enqueueCollection(id: collection.requireID(), on: db)
            let dto = try await collection.toDTO(for: db)
            try await DiscordPublicationNotifier.enqueue(dto, ping: ping, app: req.application, on: db)
            return dto
        }
        return published
    }

    /// POST /v1/collections/:collectionID/reject Rejects a collection with a reason.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the collection to reject.
    ///
    /// ## Request Body
    /// A ``CollectionRejectionDTOV1`` containing a nonempty `reason` of at most 4,000 characters after trimming whitespace:
    ///
    /// ```json
    /// {"reason":"Please review the artist credits before resubmitting"}
    /// ```
    ///
    /// - Parameter req: A moderator or administrator request containing the rejection reason.
    /// - Returns: HTTP 204 No Content.
    /// - Important: Rejection removes approval while retaining the collection, wallpapers, and images, and records the reason in moderation history.
    @Sendable
    func reject(req: Request) async throws -> HTTPStatus {
        let user = try Authorization.requireModerator(req)
        let reason = try req.content.decode(CollectionRejectionDTOV1.self).reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty, reason.count <= 4000 else { throw Abort(.badRequest, reason: "A rejection reason of 1–4000 characters is required") }
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: req.parameters.require("collectionID", as: UUID.self), on: db)
            let collection = try await find(req, on: db)
            let wasApproved = collection.isApproved
            collection.isApproved = false
            collection.reviewState = .rejected
            try await collection.save(on: db)
            try await record(collection, user: Authorization.actor(for: req), action: .rejected, reason: reason, on: db)
            if wasApproved {
                try await FirebaseReplication.enqueueUnpublication(id: collection.requireID(), on: db)
            }
            return .noContent
        }
    }

    /// POST /v1/collections/:collectionID/submit Submits a draft or rejected collection, bypassing review for verified artists.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the collection to submit.
    ///
    /// - Parameter req: An owner or accepted submitter request.
    /// - Returns: The submitted ``WallpaperCollectionDTOV1``, approved when the submitter is verified and it is nonempty.
    ///   Empty collections remain drafts until artwork is attached and submitted.
    /// - Important: Collections outside the draft or rejected state return 409.
    func submit(req: Request) async throws -> WallpaperCollectionDTOV1 {
        let user = try req.auth.require(User.self)
        let (submitted, resubmitted) = try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard let user = try await User.find(user.id, on: db) else { throw Abort(.unauthorized) }
            try await DatabaseRows.lock(WallpaperCollection.self, id: req.parameters.require("collectionID", as: UUID.self), on: db)
            let collection = try await find(req, on: db)
            if collection.ownerID != (try user.requireID()) {
                guard try await CollaborationAccess.canSubmit(userID: user.requireID(), collectionID: collection.requireID(), on: db) else { throw Abort(.forbidden) }
            }
            guard collection.reviewState == .rejected || collection.reviewState == .draft else { throw Abort(.conflict) }
            let resubmitted = collection.reviewState == .rejected
            try await submitCollection(collection, user: user, actor: Authorization.actor(for: req),
                                       action: resubmitted ? .resubmitted : .submitted, on: db)
            let dto = try await collection.toDTO(for: db)
            try await DiscordPublicationNotifier.enqueue(dto, app: req.application, on: db)
            return (dto, resubmitted)
        }
        DiscordModerationNotifier.notify(submitted, submitter: user, resubmitted: resubmitted, req: req)
        return submitted
    }

    /// GET /v1/collections/:collectionID/manage Retrieves a collection for editing or review.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the collection to retrieve.
    ///
    /// - Parameter req: An owner, moderator, or accepted editor/submitter request.
    /// - Returns: The ``WallpaperCollectionDTOV1``, including unpublished content.
    func manage(req: Request) async throws -> WallpaperCollectionDTOV1 {
        let user = try req.auth.require(User.self)
        let collection = try await find(req, on: req.db)
        if collection.ownerID != (try user.requireID()), !user.isModerator {
            let edit = try await CollaborationAccess.canEdit(userID: user.requireID(), collectionID: collection.requireID(), on: req.db)
            let submit = try await CollaborationAccess.canSubmit(userID: user.requireID(), collectionID: collection.requireID(), on: req.db)
            guard edit || submit else { throw Abort(.forbidden) }
        }
        return try await collection.toDTO(for: req.db)
    }

    /// GET /v1/collections/:collectionID/history Retrieves a collection's moderation history.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the collection to inspect.
    ///
    /// - Parameter req: An owner or moderator request.
    /// - Returns: ``ModerationEventDTOV1`` records in chronological order.
    func history(req: Request) async throws -> [ModerationEventDTOV1] {
        let user = try req.auth.require(User.self)
        let collection = try await find(req, on: req.db)
        if !user.isModerator { try CatalogAccess.requireOwner(collection.ownerID, user: user) }
        return try await ModerationEvent.query(on: req.db).filter(\.$collectionID == collection.requireID()).sort(\.$createdAt).all().map(ModerationEventDTOV1.init)
    }

    /// Applies an explicit preference after authorization, while holding the collection's row lock.
    private func applyNotificationPreference(_ preference: Bool?, to collection: WallpaperCollection) throws {
        guard let preference, preference != collection.shouldSendPublicationNotification else { return }
        guard !collection.isApproved else {
            throw Abort(.conflict, reason: "Cannot change the announcement setting of a published collection")
        }
        collection.shouldSendPublicationNotification = preference
    }

    /// Applies the current submitter's verification only after submission authorization succeeds.
    private func submitCollection(
        _ collection: WallpaperCollection, user: User, actor: User,
        action: ModerationEvent.Action, on db: any Database
    ) async throws {
        let hasWallpapers = try await collection.$wallpapers.query(on: db).count() > 0
        collection.isApproved = false
        // The portal creates the container before uploading, then submits after the batch finishes.
        collection.reviewState = hasWallpapers ? .pending : .draft
        if hasWallpapers {
            try await record(collection, user: actor, action: action, on: db)
        }
        // Empty collections are used to invite collaborators before attaching their work.
        if user.isVerifiedArtist, hasWallpapers {
            try await publish(collection, actor: actor, on: db)
        } else {
            try await collection.save(on: db)
        }
        try await FirebaseReplication.enqueueCollection(id: collection.requireID(), on: db)
    }

    /// Shares publication requirements between moderator approval and verified submissions.
    private func publish(_ collection: WallpaperCollection, actor: User, on db: any Database) async throws {
        let wallpapers = try await collection.$wallpapers.query(on: db).all()
        guard !wallpapers.isEmpty else { throw Abort(.badRequest, reason: "Cannot approve an empty collection") }
        guard let ownerID = collection.ownerID, let owner = try await User.find(ownerID, on: db) else {
            throw Abort(.conflict, reason: "Assign an owner to the collection before approving it")
        }
        for wall in wallpapers {
            let artistIDs = try await wall.$artists.get(on: db).map { try $0.requireID() }
            try await CatalogAccess.validateArtists(artistIDs, user: owner, collectionIDs: [collection.requireID()], on: db)
        }
        collection.isApproved = true
        collection.reviewState = .approved
        try await collection.save(on: db)
        try await record(collection, user: actor, action: .approved, on: db)
    }

    private func find(_ req: Request, on db: any Database) async throws -> WallpaperCollection {
        guard let collection = try await WallpaperCollection.find(req.parameters.get("collectionID"), on: db) else { throw Abort(.notFound) }
        return collection
    }

    private func record(_ collection: WallpaperCollection, user: User, action: ModerationEvent.Action, reason: String? = nil, on db: any Database) async throws {
        try await ModerationEvent(
            collectionID: collection.requireID(),
            actorID: user.requireID(),
            action: action,
            reason: reason
        ).create(on: db)
    }

    private func attachInitialWallpapers(_ dtos: [WallpaperDTOV1], collection: WallpaperCollection, user: User, on db: any Database) async throws {
        let suppliedIDs = dtos.compactMap(\.id)
        guard Set(suppliedIDs).count == suppliedIDs.count else {
            throw Abort(.badRequest, reason: "Wallpaper IDs must be unique within a collection")
        }
        try await DatabaseRows.lock(Wallpaper.self, ids: suppliedIDs, on: db)
        var walls: [Wallpaper] = []
        for dto in dtos {
            if let id = dto.id, let wall = try await Wallpaper.find(id, on: db) {
                try CatalogAccess.requireOwner(wall.ownerID, user: user)
                let artistIDs = try await wall.$artists.get(on: db).map { try $0.requireID() }
                try await CatalogAccess.validateArtists(artistIDs, user: user, collectionIDs: [collection.requireID()], on: db)
                walls.append(wall)
            } else {
                let userID = try user.requireID()
                let ids = dto.artists?.compactMap(\.id) ?? [userID]
                try await CatalogAccess.validateArtists(ids, user: user, collectionIDs: [collection.requireID()], on: db)
                let wall = try dto.toModel()
                wall.ownerID = try user.requireID()
                try await UploadAssets.validate([wall.imageURL, wall.proxyImageURL], ownerID: user.requireID(), on: db)
                try await wall.create(on: db)
                for id in Set(ids) {
                    guard let artist = try await User.find(id, on: db) else { throw Abort(.notFound) }
                    try await wall.$artists.attach(artist, on: db)
                }
                walls.append(wall)
            }
        }
        for (order, wall) in walls.enumerated() {
            try await WallpaperCollectionWallpaperPivot(
                wallpaper: wall, wallpaperCollection: collection, order: order
            ).create(on: db)
        }
    }
}

extension WallpaperCollectionsController {
    /// POST /v1/collections/:collectionID/wallpapers Creates a wallpaper from a raw image upload and appends it to the collection.
    ///
    /// Uses the same raw upload body and query parameters as ``HTTP-POST-_2Fv1_2Fwallpapers``.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the target collection.
    ///
    /// - Parameter req: The collection owner's authenticated request with raw image bytes (max 20 MB) and wallpaper query metadata.
    /// - Returns: The newly created ``WallpaperDTOV1``.
    /// - Important: The caller must own the collection, and every credited artist must have accepted `credit` permission for it.
    ///   Creating a wallpaper in a collection withdraws approval from that collection. `collectionIDs` query input is rejected.
    @Sendable
    func createWallpaper(req: Request) async throws -> WallpaperDTOV1 {
        try await WallpaperController().create(req: req)
    }

    /// POST /v1/collections/:collectionID/wallpapers/url Creates a wallpaper from image URLs and appends it to the collection.
    ///
    /// Uses the same ``WallpaperCreateWithURLDTOV1`` request body as ``HTTP-POST-_2Fv1_2Fwallpapers_2Furl``.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the target collection.
    ///
    /// - Parameter req: The collection owner's authenticated request with JSON image URLs and metadata.
    /// - Returns: The newly created ``WallpaperDTOV1``.
    /// - Important: The caller must own the collection, and every credited artist must have accepted `credit` permission for it.
    ///   Creating a wallpaper in a collection withdraws approval from that collection. Any `collectionIDs` field (including `null` or an empty array) is rejected.
    @Sendable
    func createWallpaperWithURL(req: Request) async throws -> WallpaperDTOV1 {
        try await WallpaperController().createWithURL(req: req)
    }

    /// PUT /v1/collections/:collectionID/wallpapers/order Reorders a collection's existing wallpapers.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the collection to reorder.
    ///
    /// ## Request Body
    /// A ``WallpaperOrderDTOV1`` containing the complete current membership set, with each wallpaper UUID listed once:
    ///
    /// ```json
    /// {
    ///   "wallpaperIDs":[
    ///     "11111111-1111-1111-1111-111111111111",
    ///     "22222222-2222-2222-2222-222222222222"
    ///   ]
    /// }
    /// ```
    ///
    /// - Parameter req: The collection owner's authenticated request.
    /// - Returns: HTTP 204 No Content.
    /// - Important: Reordering cannot add or remove members. Duplicate IDs return 400, and a mismatched membership set returns 409.
    ///   Changing the order withdraws approval from the collection, while repeating the current order leaves publication and history unchanged.
    func reorderWallpapers(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        let ids = try req.content.decode(WallpaperOrderDTOV1.self).wallpaperIDs
        guard Set(ids).count == ids.count else {
            throw Abort(.badRequest, reason: "Wallpaper IDs must be unique within a collection")
        }
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            let collectionID = try req.parameters.require("collectionID", as: UUID.self)
            try await DatabaseRows.lock(WallpaperCollection.self, id: collectionID, on: db)
            let collection = try await find(req, on: db)
            try CatalogAccess.requireOwner(collection.ownerID, user: user)
            let memberships = try await WallpaperCollectionWallpaperPivot.query(on: db)
                .filter(\.$wallpaperCollection.$id == collectionID)
                .sort(\.$order).sort(\.$wallpaper.$id).all()
            let currentIDs = memberships.map { $0.$wallpaper.id }
            guard Set(currentIDs) == Set(ids) else {
                throw Abort(.conflict, reason: "Wallpaper IDs must match current collection membership. Refresh and try again")
            }
            guard currentIDs != ids else { return .noContent }
            try await CatalogAccess.invalidate(collection, on: db)
            let byID = Dictionary(uniqueKeysWithValues: memberships.map { ($0.$wallpaper.id, $0) })
            for (order, id) in ids.enumerated() {
                guard let membership = byID[id] else { throw Abort(.conflict) }
                membership.order = order
                try await membership.save(on: db)
            }
            try await record(collection, user: Authorization.actor(for: req), action: .edited, on: db)
            return .noContent
        }
    }

    /// PUT /v1/collections/:collectionID/wallpapers/:wallpaperID Links an existing owned wallpaper to the collection.
    ///
    /// Appends the wallpaper to the end of the collection's display order.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the target collection.
    /// - `wallpaperID`: The backend UUID of the owned wallpaper to link.
    ///
    /// - Parameter req: A request from the owner of both the collection and the wallpaper, with no body required.
    /// - Returns: HTTP 204 No Content.
    /// - Important: Credited artists must have accepted `credit` permission for the target collection.
    ///   Linking a new member withdraws approval from the collection, while repeating an existing link still checks existence and ownership and leaves publication and history unchanged.
    func linkWallpaper(req: Request) async throws -> HTTPStatus {
        try await changeWallpaperMembership(req, linking: true)
    }

    /// DELETE /v1/collections/:collectionID/wallpapers/:wallpaperID Unlinks a wallpaper from the collection.
    ///
    /// Removes only this collection's link, preserving the relative order of remaining wallpapers as well as the wallpaper and image records.
    ///
    /// ## Path Parameters
    /// - `collectionID`: The backend UUID of the target collection.
    /// - `wallpaperID`: The backend UUID of the wallpaper to unlink.
    ///
    /// - Parameter req: The collection owner's authenticated request, with no body required. Wallpaper ownership is not required.
    /// - Returns: HTTP 204 No Content.
    /// - Important: Removing a member withdraws approval from the collection, while unlinking a nonmember leaves publication and history unchanged.
    func unlinkWallpaper(req: Request) async throws -> HTTPStatus {
        try await changeWallpaperMembership(req, linking: false)
    }

    private func changeWallpaperMembership(_ req: Request, linking: Bool) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        let wallpaperID = try req.parameters.require("wallpaperID", as: UUID.self)
        return try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            let collectionID = try req.parameters.require("collectionID", as: UUID.self)
            try await DatabaseRows.lock(WallpaperCollection.self, id: collectionID, on: db)
            let collection = try await find(req, on: db)
            try CatalogAccess.requireOwner(collection.ownerID, user: user)
            try await DatabaseRows.lock(Wallpaper.self, id: wallpaperID, on: db)
            let membership = try await WallpaperCollectionWallpaperPivot.query(on: db)
                .filter(\.$wallpaperCollection.$id == collectionID)
                .filter(\.$wallpaper.$id == wallpaperID).first()
            if linking {
                guard let wall = try await Wallpaper.find(wallpaperID, on: db) else { throw Abort(.notFound) }
                try CatalogAccess.requireOwner(wall.ownerID, user: user)
                guard membership == nil else { return .noContent }
                let artistIDs = try await wall.$artists.get(on: db).map { try $0.requireID() }
                try await CatalogAccess.validateArtists(artistIDs, user: user, collectionIDs: [collectionID], on: db)
                // Capture the published membership before changing its links.
                try await CatalogAccess.invalidate(collection, on: db)
                try await collection.appendWallpaper(wall, on: db)
            } else {
                guard let membership else { return .noContent }
                try await CatalogAccess.invalidate(collection, on: db)
                try await membership.delete(on: db)
            }
            try await record(collection, user: Authorization.actor(for: req),
                             action: linking ? .wallpaperLinked : .wallpaperUnlinked,
                             reason: wallpaperID.uuidString, on: db)
            return .noContent
        }
    }
}
