import Vapor
import Fluent
import SystemPackage
import Foundation

/// Serves public profiles, self-service account changes, API keys, and administrative profile fields.
struct UserController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        // Public user endpoints: /users
        let users = routes.grouped("users")
        let admin = routes.grouped(Authenticator()).grouped("admin", "users")
        admin.post(use: createImported)
        admin.put(":userID", "access", use: setAccess)
        admin.put(":userID", "team", use: setTeam)
        admin.put(":userID", "verified", use: setVerifiedArtist)
        users.get(use: self.index)
        users.group("team") { team in
            team.get(use: self.teamIndex)
        }
        users.group(":userID") { user in
            user.get(use: self.get)
            user.get("wallpapers", use: self.userWallpapers)
            user.get("collections", use: self.userCollections)
        }
        
        // Authenticated user endpoints: /me
        let me = routes.grouped(Authenticator()).grouped("me")
        me.get("access", use: getAccess)
        me.get(use: self.getMe)
        me.get("wallpapers", use: self.myWallpapers)
        me.get("collections", use: self.myCollections)
        me.on(.POST, body: .collect(maxSize: "20mb"), use: self.create)
        me.on(.PUT, body: .collect(maxSize: "20mb"), use: self.update)
        me.delete(use: self.delete)


        let accessKeys = me.grouped("access-keys")
        accessKeys.get(use: listAccessKeys)
        accessKeys.post(use: createAccessKey)
        accessKeys.group(":accessKeyID") { accessKey in
            accessKey.delete(use: deleteAccessKey)
        }
    }

    /// GET /v1/me/access Returns the authenticated user's effective access role.
    ///
    /// - Parameter req: The authenticated request.
    /// - Returns: The backend user ID, effective access role, and API-key eligibility for the acting user.
    func getAccess(req: Request) async throws -> UserAccessResponseDTOV1 {
        let user = try req.auth.require(User.self)
        return UserAccessResponseDTOV1(id: try user.requireID(), accessRole: user.isAdmin ? .admin : user.accessRole,
                              canManageAPIKeys: user.canManageAPIKeys)
    }

    // MARK: - Admin Endpoints (/admin/users)

    /// POST /v1/admin/users creates an unlinked member profile and returns 201 with its public DTO.
    ///
    /// `name` is required. An optional backend `id` supports stable creation requests,
    /// but a duplicate returns 409 without replacing the existing profile.
    /// New profiles receive a Firebase mapping to their backend UUID. Historical
    /// Firebase profiles should use the gated catalog importer to retain their legacy destinations.
    /// Supplied social and tip links must be web URLs on their corresponding platforms.
    /// Linking Clerk and granting administrative access are separate operations.
    ///
    /// - Important: A name that is blank, reserved, or contains blocked language returns 400. See <doc:APIConventions> for profile name and link validation rules.
    func createImported(req: Request) async throws -> Response {
        try Authorization.requireAdmin(req)
        let input = try req.content.decode(ImportedUserRequestDTOV1.self)
        try input.socials?.validateSocialLinks()
        let user = try input.toModel()
        try ProfileName.validate(user.name)
        do {
            try await req.db.transaction { db in
                try await user.create(on: db)
                try await FirebaseReplication.enqueueNewUser(user, on: db)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "User creation conflicted with an existing record. Check the backend user ID")
        }
        let response = Response(status: .created)
        try response.content.encode(user.toPublicDTO())
        return response
    }

    /// PUT /v1/admin/users/:userID/access Changes a user's administrative access.
    ///
    /// ## Path Parameters
    /// - `userID`: The backend UUID of the user to update.
    ///
    /// ## Request Body
    /// An ``UserAccessRequestDTOV1`` containing `accessRole` (`member`, `moderator`, or `admin`).
    ///
    /// - Parameter req: An administrator request containing the target user and role.
    /// - Returns: The target user's ID and effective access role.
    /// - Important: Administrators cannot change their own access. Unlinked users and configured administrators return 409.
    func setAccess(req: Request) async throws -> UserAccessResponseDTOV1 {
        let actor = try Authorization.requireAdmin(req)
        return try await req.db.transaction { db in
            let user = try await lockedUser(req, on: db)
            let userID = try user.requireID()
            guard user.id != actor.id else { throw Abort(.conflict, reason: "Another administrator must change your access") }
            guard let clerkID = user.clerkID, !clerkID.isEmpty else {
                throw Abort(.conflict, reason: "This user must finish account registration before their access can be changed")
            }
            guard !Constants.adminClerkIDs.contains(clerkID) else {
                throw Abort(.conflict, reason: "This administrator’s access cannot be changed here")
            }
            user.accessRole = try req.content.decode(UserAccessRequestDTOV1.self).accessRole
            try await user.save(on: db)
            return UserAccessResponseDTOV1(id: userID, accessRole: user.isAdmin ? .admin : user.accessRole,
                                  canManageAPIKeys: user.canManageAPIKeys)
        }
    }

    /// PUT /v1/admin/users/:userID/team Updates a user's public team membership.
    ///
    /// ## Path Parameters
    /// - `userID`: The backend UUID of the user to update.
    ///
    /// ## Request Body
    /// A ``UserTeamRequestDTOV1`` containing `isTeamMember`, `roles`, and optional `primaryRole` and `order`.
    ///
    /// - Parameter req: An administrator request containing the public team fields.
    /// - Returns: The updated ``UserDTOV1``.
    /// - Note: Public team titles do not grant administrative access.
    func setTeam(req: Request) async throws -> UserDTOV1 {
        try Authorization.requireAdmin(req)
        let payload = try req.content.decode(UserTeamRequestDTOV1.self)
        let user = try await req.db.transaction { db in
            let user = try await lockedUser(req, on: db)
            user.isTeamMember = payload.isTeamMember
            user.roles = payload.roles
            user.primaryRole = payload.primaryRole
            user.order = payload.order
            try await user.save(on: db)
            try await FirebaseReplication.enqueueUser(id: user.requireID(), on: db)
            return user
        }
        return try await user.toUserDTO(on: req.db)
    }

    /// PUT /v1/admin/users/:userID/verified Updates an artist's public verification status.
    ///
    /// - Parameter req: An administrator request containing `isVerifiedArtist`.
    /// - Returns: The updated ``UserDTOV1``.
    func setVerifiedArtist(req: Request) async throws -> UserDTOV1 {
        try Authorization.requireAdmin(req)
        let payload = try req.content.decode(UserVerifiedArtistRequestDTOV1.self)
        let user = try await req.db.transaction { db in
            let user = try await lockedUser(req, on: db)
            user.isVerifiedArtist = payload.isVerifiedArtist
            try await user.save(on: db)
            try await FirebaseReplication.enqueueUser(id: user.requireID(), on: db)
            return user
        }
        return try await user.toUserDTO(on: req.db)
    }

    /// Re-read after locking so concurrent profile edits or merges cannot be overwritten.
    private func lockedUser(_ req: Request, on db: any Database) async throws -> User {
        guard let initial = try await User.find(req.parameters.get("userID"), on: db) else { throw Abort(.notFound) }
        try await DatabaseRows.lock(User.self, id: initial.requireID(), on: db)
        guard let current = try await User.find(initial.id, on: db) else {
            throw Abort(.conflict, reason: "This profile was merged or deleted. Refresh and try again")
        }
        return current
    }

    // MARK: - Public Endpoints (/users)

    /// GET /v1/users Retrieves all users
    ///
    /// ## Query Parameters
    /// - `page` (optional): Page number for pagination (defaults to 1)
    /// - `per` (optional): Number of items per page (defaults to 10)
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing query parameters
    /// - Returns: Vapor `Page` with an array of ``UserDTOV1`` objects containing user information
    func index(req: Request) async throws -> Page<UserDTOV1> {
        let pagination = try req.publicReadPagination()
        let page = try await req.application.publicDatabaseReadCache.userPages.read(.index(pagination)) {
            try await PublicUserRecord.query(on: req.db).sort(\.$name, .ascending)
                .paginate(pagination.request).map(PublicUserRecord.init)
        }
        return page.map { $0.toDTO() }
    }

    /// GET /v1/users/team Retrieves all team members
    ///
    /// ## Query Parameters
    /// - `page` (optional): Page number for pagination (defaults to 1)
    /// - `per` (optional): Number of items per page (defaults to 10)
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing query parameters
    /// - Returns: Vapor `Page` with an array of ``UserDTOV1`` objects containing team member information
    func teamIndex(req: Request) async throws -> Page<UserDTOV1> {
        let pagination = try req.publicReadPagination()
        let page = try await req.application.publicDatabaseReadCache.userPages.read(.team(pagination)) {
            try await PublicUserRecord.query(on: req.db).filter(\.$isTeamMember == true)
                .sort(\.$order, .ascending).paginate(pagination.request).map(PublicUserRecord.init)
        }
        return page.map { $0.toDTO() }
    }

    /// GET /v1/users/:userID Retrieves a specific user by ID
    ///
    /// ## Path Parameters
    /// - `userID`: The unique identifier of the user
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing the user ID parameter
    /// - Returns: ``UserDTOV1`` object containing user information minus Authorized Publishers
    func get(req: Request) async throws -> UserDTOV1 {
        let id = try req.publicReadID("userID")
        let user = try await req.application.publicDatabaseReadCache.users.read(id) {
            guard let model = try await PublicUserRecord.query(on: req.db).filter(\.$id == id).first() else {
                throw Abort(.notFound, reason: "User not found")
            }
            return try PublicUserRecord(model)
        }
        return user.toDTO()
    }
    
    /// GET /v1/users/:userID/wallpapers Retrieves a user's wallpapers without embedding collection graphs.
    func userWallpapers(req: Request) async throws -> Page<WallpaperSummaryDTOV1> {
        let userID = try publicArtistID(from: req)
        let pagination = try req.publicReadPagination()
        let key = PublicArtistWallpaperPageKey(artistID: userID, pagination: pagination)
        let page = try await req.application.publicDatabaseReadCache.artistWallpaperPages.read(key) {
            try await req.db.transaction { db in
                try await DatabaseRows.beginSnapshot(on: db, readOnly: true)
                try await requirePublicArtist(userID, on: db)
                let models = try await creditedWallpapers(for: userID, on: db).publiclyVisible()
                    .paginate(pagination.request)
                return try await PublicWallpaperSummaryPageRecords(models, on: db)
            }
        }
        return page.toDTOPage()
    }

    /// GET /v1/users/:userID/collections Retrieves distinct collections containing a user's wallpapers.
    func userCollections(req: Request) async throws -> Page<WallpaperCollectionDTOV1> {
        let userID = try publicArtistID(from: req)
        let pagination = try req.publicReadPagination()
        let page = try await req.application.publicDatabaseReadCache.collectionPages.read(.artist(userID, pagination)) {
            try await req.db.transaction { db in
                try await DatabaseRows.beginSnapshot(on: db, readOnly: true)
                try await requirePublicArtist(userID, on: db)
                let models = try await creditedCollections(for: userID, on: db).filter(\.$isApproved == true)
                    .paginate(pagination.request)
                return try await PublicCollectionPageRecords(models, on: db)
            }
        }
        return page.toDTOPage()
    }

    // MARK: - Authenticated Endpoints (/me)

    /// GET /v1/me Retrieves the authenticated user's full profile
    ///
    /// - Parameters:
    ///   - req: The HTTP request
    /// - Returns: ``UserDTOV1`` object containing the authenticated user's information including authorized publishers
    func getMe(req: Request) async throws -> UserDTOV1 {
        let user = try req.auth.require(User.self)
        return try await user.toUserDTO(on: req.db)
    }
    
    /// GET /v1/me/wallpapers Retrieves the authenticated user's wallpapers without embedding collection graphs.
    func myWallpapers(req: Request) async throws -> Page<WallpaperSummaryDTOV1> {
        let user = try req.auth.require(User.self)
        return try await wallpaperPage(for: user.requireID(), req: req)
    }
    
    /// GET /v1/me/collections Retrieves distinct collections containing the authenticated user's wallpapers.
    func myCollections(req: Request) async throws -> Page<WallpaperCollectionDTOV1> {
        let user = try req.auth.require(User.self)
        return try await collectionPage(for: user.requireID(), req: req)
    }

    /// POST /v1/me Creates a new user with image upload
    ///
    /// ## Request Body
    /// Raw image data (max 20MB) in the request body
    ///
    /// ## Query Parameters
    /// ### Required Fields
    /// - `name`: Profile name
    /// - `color`: Profile color
    ///
    /// ### Optional Fields
    /// - `longDescription`: Detailed profile description
    /// - `shortDescription`: Brief profile description
    /// - Social fields: `facebook`, `twitter`, `linkedin`, `instagram`, `bluesky`, `github`, `mastodon`, `website`, `youtube`
    /// - Tip fields: `kofi`, `patreon`, `buymeacoffee`, `paypal`, `venmo`, `cashapp`
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing image data and query parameters
    /// - Returns: ``UserDTOV1`` for a new profile without team membership
    /// - Important: This legacy route returns 409 after normal Clerk authentication provisions the profile.
    ///   Supplied social and tip links must be web URLs on their corresponding platforms.
    /// - Important: A name that is blank, reserved, or contains blocked language returns 400. See <doc:APIConventions> for profile name and link validation rules.
    func create(req: Request) async throws -> UserDTOV1 {
        guard let bearerKey = req.headers.bearerAuthorization?.token,
                let clerkClaims = try? await Authenticator.verifyClerkToken(bearerKey, on: req)
        else {
            throw Abort(.unauthorized)
        }
        
        guard try await User.query(on: req.db).filter(\.$clerkID == clerkClaims.id).first() == nil else {
            throw Abort(.conflict, reason: "Profile already exists")
        }

        // Get image data directly from request body
        guard let bodyData = req.body.data else {
            throw Abort(.badRequest, reason: "No image data provided")
        }
        
        // Create a File object from the body data
        let imageFile = File(data: bodyData, filename: "uploaded_image")
        
        // Decode query parameters using Vapor's Content API
        let query = try req.query.decode(ProfileCreateQueryV1.self)
        
        // Validate required fields for creation
        guard let name = query.name else {
            throw Abort(.badRequest, reason: "Name is required")
        }
        try ProfileName.validate(name)
        
        guard let color = query.color, !color.isEmpty else {
            throw Abort(.badRequest, reason: "Color is required")
        }
        
        guard query.order == nil, query.primaryRole == nil, query.parsedRoles.isEmpty else {
            throw Abort(.forbidden, reason: "Team roles are managed by administrators")
        }
        try query.validateSocialLinks()
        
        // Create team member model
        let member = User(
            clerkID: clerkClaims.id,
            name: name,
            imageURL: URL(string: "about:blank")!,
            color: color,
            order: nil,
            primaryRole: nil,
            roles: [],
            longDescription: query.longDescription,
            shortDescription: query.shortDescription,
            socials: query.parsedSocials,
            isTeamMember: false
        )
        
        try await req.db.transaction { db in
            guard try await User.query(on: db).filter(\.$clerkID == clerkClaims.id).first() == nil else {
                throw Abort(.conflict, reason: "Profile already exists")
            }
            try await member.save(on: db)
            try await FirebaseReplication.enqueueNewUser(member, on: db)
        }
        req.auth.login(member)
        // If storage fails, the persisted profile can be recovered with GET /me and PUT /me.
        let cloudflareResponse = try await UploadAssets.upload(req: req, file: imageFile)
        guard let publicVariant = cloudflareResponse.publicVariant else { throw Abort(.badGateway) }
        try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: member.requireID(), on: db)
            guard try await User.find(member.id, on: db) != nil else { throw Abort(.unauthorized) }
            try await UploadAssets.validate([publicVariant], ownerID: member.requireID(), on: db)
            member.imageURL = publicVariant
            try await member.save(on: db)
            try await FirebaseReplication.enqueueUser(id: member.requireID(), on: db)
            try await ClerkProfileUpdate.enqueue(user: member, image: true, on: db)
        }
        
        return try await member.toUserDTO(on: req.db)
    }

    /// PUT /v1/me Updates the authenticated user
    ///
    /// ## Request Body
    /// Raw image data (max 20MB) in the request body (only if replacing image)
    ///
    /// ## Query Parameters
    /// ### Optional Fields
    /// - `name`: New user name
    /// - `color`: New user color
    /// - `longDescription`: New detailed description
    /// - `shortDescription`: New brief description
    /// - Social fields: `facebook`, `twitter`, `linkedin`, `instagram`, `bluesky`, `github`, `mastodon`, `website`, `youtube`
    /// - Tip fields: `kofi`, `patreon`, `buymeacoffee`, `paypal`, `venmo`, `cashapp`
    /// - `replaceImage`: Boolean to indicate if image should be replaced
    ///
    /// - Parameters:
    ///   - req: The HTTP request containing update parameters and optional image data
    /// - Returns: ``UserDTOV1`` object for the updated user
    /// - Note: Omitting social and tip fields preserves them, while passing empty strings clears them. Send only changed links, since resubmitting an unchanged legacy value validates it under the current rules.
    ///   Supplied links must be valid platform URLs, or the request returns 400 before uploading images or writing data.
    ///   Team role fields are rejected and must use the administrator route.
    /// - Important: Omitting `name` or passing an empty string keeps the current name. Any other name that is blank, reserved, or contains blocked language returns 400. See <doc:APIConventions> for profile name and link validation rules.
    func update(req: Request) async throws -> UserDTOV1 {
        let existing = try req.auth.require(User.self)
        
        // Decode query parameters using Vapor's Content API
        let query = try req.query.decode(ProfileUpdateQueryV1.self)
        let name = query.name.flatMap { $0.isEmpty ? nil : $0 }
        if let name { try ProfileName.validate(name) }
        
        guard query.order == nil, query.primaryRole == nil, query.roles == nil else {
            throw Abort(.forbidden, reason: "Team roles are managed by administrators")
        }
        try query.validateSocialLinks()

        // Get image file directly from request body (if replacing image)
        let imageFile: File?
        if query.replaceImage == true {
            guard let bodyData = req.body.data else {
                throw Abort(.badRequest, reason: "No image data provided for replacement")
            }
            imageFile = File(data: bodyData, filename: "replaced_image")
        } else {
            imageFile = nil
        }
        
        // Handle image replacement if requested
        if query.replaceImage == true, let imageFile = imageFile {
            // Process and upload new image
            let cloudflareResponse = try await UploadAssets.upload(req: req, file: imageFile)
            guard let publicVariant = cloudflareResponse.publicVariant else {
                throw Abort(.internalServerError, reason: "The image could not be processed. Please try again")
            }
            existing.imageURL = publicVariant
        }
        
        let current = try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: existing.requireID(), on: db)
            guard let current = try await User.find(existing.id, on: db) else { throw Abort(.unauthorized) }
            let oldName = current.name
            let oldImageURL = current.imageURL
            // Update user fields if provided
            if let name {
                current.name = name
            }

            if let color = query.color, !color.isEmpty {
                current.color = color
            }

            if let longDescription = query.longDescription {
                current.longDescription = longDescription
            }

            if let shortDescription = query.shortDescription {
                current.shortDescription = shortDescription
            }

            query.updateSocials(current.socials)

            if query.replaceImage == true {
                try await UploadAssets.validate([existing.imageURL], ownerID: existing.requireID(), on: db)
                current.imageURL = existing.imageURL
            }
            try await current.save(on: db)
            try await FirebaseReplication.enqueueUser(id: current.requireID(), refreshCollections: current.name != oldName, on: db)
            try await ClerkProfileUpdate.enqueue(user: current, image: current.imageURL != oldImageURL, on: db)
            return current
        }
        
        return try await current.toUserDTO(on: req.db)
    }

    /// DELETE /v1/me Deletes the authenticated user and cleans up owned uploads.
    ///
    /// Profile and wallpaper references protect image bytes across delivery variants. Recent in-flight uploads return 409,
    /// and unresolved uploads become eligible for cleanup after one hour.
    ///
    /// - Parameters:
    ///   - req: The HTTP request.
    /// - Returns: HTTP 204 No Content on successful deletion.
    /// - Important: Remove owned collections, owned wallpapers, and artist credits before deleting the profile so shared work is preserved.
    ///   A provider failure can leave the account present with its avatar cleared and some uploads already deleted. Retry this route to finish cleanup, as there is no automatic retry worker. Deleting the backend profile does not delete the Clerk sign-in account.
    func delete(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        
        let userID = try user.requireID()
        try await UploadAssets.cleanUpForAccountDeletion(user: user, req: req)
        do {
            try await req.db.transaction { db in
                try await DatabaseRows.lock(User.self, id: userID, on: db)
                let hasCredits = try await WallpaperArtistPivot.query(on: db)
                    .filter(\.$artist.$id == userID).count() > 0
                let ownsCollections = try await WallpaperCollection.query(on: db).filter(\.$ownerID == userID).count() > 0
                let ownsWallpapers = try await Wallpaper.query(on: db).filter(\.$ownerID == userID).count() > 0
                guard !hasCredits, !ownsCollections, !ownsWallpapers else {
                    throw Abort(.conflict, reason: "Remove owned collections, wallpapers, and artist credits before deleting your account")
                }

                // Remove this user's ID from legacy publisher lists in the same transaction.
                let usersWithRef = try await User.query(on: db).all()
                    .filter { $0.authorizedPublishers.contains(userID) }
                try await DatabaseRows.lock(User.self, ids: usersWithRef.map { try $0.requireID() }, on: db)
                for candidate in usersWithRef {
                    guard let other = try await User.find(candidate.id, on: db) else { continue }
                    other.authorizedPublishers.removeAll { $0 == userID }
                    try await other.save(on: db)
                }
                try await UploadAssets.requireAccountCleanup(userID: userID, on: db)
                let deletions = try await FirebaseReplication.captureDeletion(kind: .user, id: userID, on: db)
                try await user.delete(on: db)
                try await FirebaseReplication.enqueueDeletion(deletions, on: db)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "Your account could not be deleted because it still owns content or has artist credits")
        }

        return .noContent
    }
    
    // MARK: - Access Keys (/me/access-keys)

    /// GET /v1/me/access-keys
    /// Lists API key metadata for the acting, Clerk-linked team member.
    ///
    /// - Parameter req: The HTTP request
    /// - Returns: Existing API keys without raw key values
    func listAccessKeys(req: Request) async throws -> [APIKeyDTOV1] {
        let user = try Authorization.requireAPIKeyOwner(req)
        let userID = try user.requireID()

        return try await User.AccessKey.query(on: req.db)
            .filter(\.$user.$id == userID)
            .sort(\.$name, .ascending)
            .all()
            .map { try $0.toDTO() }
    }

    /// POST /v1/me/access-keys
    /// Generates a new API key for the acting, Clerk-linked team member.
    ///
    /// ## Request Body
    /// An ``APIKeyCreateRequestDTOV1`` containing a nonblank `name`:
    ///
    /// ```json
    /// {"name":"Catalog client"}
    /// ```
    ///
    /// - Parameter req: The HTTP request.
    /// - Returns: API key metadata including the one-time raw `sk_` key. Save the raw key when it is created, as later list calls return metadata only.
    func createAccessKey(req: Request) async throws -> APIKeyDTOV1 {
        let user = try Authorization.requireAPIKeyOwner(req)
        let payload = try req.content.decode(APIKeyCreateRequestDTOV1.self)
        let trimmedName = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !trimmedName.isEmpty else {
            throw Abort(.badRequest, reason: "API key name is required")
        }

        let rawKeyBody = [UUID().uuidString, UUID().uuidString]
            .joined(separator: ".")
            .replacingOccurrences(of: "-", with: "")
        let rawKey = "sk_\(rawKeyBody)"
        let accessKey = try User.AccessKey(name: trimmedName, key: rawKey)
        accessKey.$user.id = try user.requireID()

        try await accessKey.save(on: req.db)

        var dto = try accessKey.toDTO()
        dto.key = rawKey
        return dto
    }

    /// DELETE /v1/me/access-keys/:accessKeyID
    /// Revokes an API key owned by the acting, Clerk-linked team member.
    ///
    /// - Parameter req: The HTTP request
    /// - Returns: HTTP 204 No Content on successful deletion
    func deleteAccessKey(req: Request) async throws -> HTTPStatus {
        let user = try Authorization.requireAPIKeyOwner(req)
        let userID = try user.requireID()

        guard let accessKeyID = req.parameters.get("accessKeyID") else {
            throw Abort(.badRequest, reason: "API key ID is required")
        }

        guard let accessKey = try await User.AccessKey.query(on: req.db)
            .filter(\.$id == accessKeyID)
            .filter(\.$user.$id == userID)
            .first()
        else {
            throw Abort(.notFound, reason: "API key not found")
        }

        try await accessKey.delete(on: req.db)
        return .noContent
    }

}

extension UserController {
    private func publicArtistID(from req: Request) throws -> UUID {
        guard let userIDString = req.parameters.get("userID"), let userID = UUID(uuidString: userIDString) else {
            throw Abort(.badRequest, reason: "Invalid user ID")
        }
        return userID
    }

    private func requirePublicArtist(_ userID: UUID, on db: any Database) async throws {
        guard try await User.query(on: db).field(\.$id).filter(\.$id == userID).first() != nil else {
            throw Abort(.notFound, reason: "User not found")
        }
    }

    private func creditedWallpapers(for userID: UUID, on db: any Database) -> QueryBuilder<Wallpaper> {
        Wallpaper.query(on: db)
            .join(WallpaperArtistPivot.self, on: \WallpaperArtistPivot.$wallpaper.$id == \Wallpaper.$id)
            .filter(WallpaperArtistPivot.self, \.$artist.$id == userID)
            .sort(\.$lastUpdateDate, .descending)
    }

    private func creditedCollections(for userID: UUID, on db: any Database) -> QueryBuilder<WallpaperCollection> {
        WallpaperCollection.query(on: db)
            .join(WallpaperCollectionWallpaperPivot.self,
                  on: \WallpaperCollectionWallpaperPivot.$wallpaperCollection.$id == \WallpaperCollection.$id)
            .join(WallpaperArtistPivot.self,
                  on: \WallpaperArtistPivot.$wallpaper.$id == \WallpaperCollectionWallpaperPivot.$wallpaper.$id)
            .filter(WallpaperArtistPivot.self, \.$artist.$id == userID)
            // Compare collection fields alone so multiple credited wallpapers cannot duplicate a collection.
            .fields(for: WallpaperCollection.self).unique()
            .sort(\.$lastUpdateDate, .descending).sort(\.$id, .ascending)
    }

    private func wallpaperPage(for userID: UUID, req: Request) async throws -> Page<WallpaperSummaryDTOV1> {
        let page = try await creditedWallpapers(for: userID, on: req.db).paginate(for: req)
        return try await Page(items: page.items.asyncMap { try await $0.toSummaryDTO(on: req.db) }, metadata: page.metadata)
    }

    private func collectionPage(for userID: UUID, req: Request) async throws -> Page<WallpaperCollectionDTOV1> {
        let page = try await creditedCollections(for: userID, on: req.db).paginate(for: req)
        return try await Page(items: page.items.asyncMap { try await $0.toDTO(for: req.db) }, metadata: page.metadata)
    }
}
