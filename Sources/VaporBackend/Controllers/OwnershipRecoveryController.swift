import Fluent
import Vapor

/// Serves administrator recovery of ownerless historical catalog records.
struct OwnershipRecoveryController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let owners = routes.grouped(Authenticator()).grouped("admin", "ownership")
        owners.get("options", use: options)
        owners.post(":kind", ":resourceID", use: assign)
        owners.get(use: history)
    }
    /// GET /v1/admin/ownership/options Lists ownerless resources and eligible owners for selection.
    func options(req: Request) async throws -> OwnershipRecoveryOptionsDTOV1 {
        try Authorization.requireAdmin(req)
        let collections = try await WallpaperCollection.query(on: req.db)
            .filter(\.$ownerID == nil).sort(\.$name, .ascending)
            .with(\.$wallpapers).all()
        let wallpapers = try await Wallpaper.query(on: req.db)
            .filter(\.$ownerID == nil).sort(\.$name, .ascending).all()
        let users = try await User.query(on: req.db)
            .sort(\.$name, .ascending).all()
        let collectionChoices = try collections.map { collection in
            let imageURLs = collection.wallpapers.sorted { $0.name < $1.name }.map(\.proxyImageURL)
            return OwnershipRecoveryChoiceDTOV1(id: try collection.requireID(), name: collection.name,
                          imageURL: imageURLs.first, imageURLs: imageURLs)
        }
        return try OwnershipRecoveryOptionsDTOV1(
            collections: collectionChoices,
            wallpapers: wallpapers.map { OwnershipRecoveryChoiceDTOV1(id: try $0.requireID(), name: $0.name, imageURL: $0.proxyImageURL, imageURLs: nil) },
            owners: users.filter { $0.clerkID?.isEmpty == false }
                .map { OwnershipRecoveryChoiceDTOV1(id: try $0.requireID(), name: $0.name, imageURL: $0.imageURL, imageURLs: nil) },
            collectionOwners: users.map { OwnershipRecoveryChoiceDTOV1(id: try $0.requireID(), name: $0.name, imageURL: $0.imageURL, imageURLs: nil) }
        )
    }
    /// GET /v1/admin/ownership Returns the ownership recovery audit.
    ///
    /// ## Query Parameters
    /// - `page` (optional): Page number, starting at 1.
    /// - `per` (optional): Number of records per page.
    ///
    /// - Parameter req: An administrator request containing pagination parameters.
    /// - Returns: A page of ``OwnershipAssignmentDTOV1`` records, newest first.
    func history(req: Request) async throws -> Page<OwnershipAssignmentDTOV1> {
        try Authorization.requireAdmin(req)
        let page = try await OwnershipAssignment.query(on: req.db).sort(\.$createdAt, .descending).paginate(for: req)
        let collectionIDs = page.items.filter { $0.resourceKind == .collection }.map(\.resourceID)
        let wallpaperIDs = page.items.filter { $0.resourceKind == .wallpaper }.map(\.resourceID)
        let userIDs = Array(Set(page.items.flatMap { [$0.ownerID, $0.actorID] }))
        let collections = try await WallpaperCollection.query(on: req.db)
            .filter(\.$id ~~ collectionIDs).with(\.$wallpapers).all()
        let wallpapers = try await Wallpaper.query(on: req.db).filter(\.$id ~~ wallpaperIDs).all()
        let users = try await User.query(on: req.db).filter(\.$id ~~ userIDs).all()
        let collectionsByID = Dictionary(uniqueKeysWithValues: collections.compactMap { collection in
            collection.id.map { ($0, collection) }
        })
        let wallpapersByID = Dictionary(uniqueKeysWithValues: wallpapers.compactMap { wallpaper in
            wallpaper.id.map { ($0, wallpaper) }
        })
        let usersByID = Dictionary(uniqueKeysWithValues: users.compactMap { user in
            user.id.map { ($0, user) }
        })
        let items = page.items.map { assignment in
            let collection = collectionsByID[assignment.resourceID]
            let wallpaper = wallpapersByID[assignment.resourceID]
            let owner = usersByID[assignment.ownerID]
            let resourceName: String?
            let resourceImageURL: URL?
            switch assignment.resourceKind {
            case .collection:
                resourceName = collection?.name
                resourceImageURL = collection?.wallpapers.sorted { $0.name < $1.name }.first?.proxyImageURL
            case .wallpaper:
                resourceName = wallpaper?.name
                resourceImageURL = wallpaper?.proxyImageURL
            }
            return OwnershipAssignmentDTOV1(
                assignment,
                resourceName: resourceName,
                resourceImageURL: resourceImageURL,
                ownerName: owner?.name,
                ownerImageURL: owner?.imageURL,
                actorName: usersByID[assignment.actorID]?.name
            )
        }
        return Page(items: items, metadata: page.metadata)
    }
    /// POST /v1/admin/ownership/:kind/:resourceID assigns an ownerless resource.
    ///
    /// ## Path Parameters
    /// - `kind`: `collection` or `wallpaper`.
    /// - `resourceID`: The backend UUID of the ownerless resource.
    ///
    /// ## Request Body
    /// An ``OwnershipRecoveryRequestDTOV1`` containing an existing backend UUID as `ownerID`
    /// and a nonempty `reason` of at most 4,000 characters after trimming whitespace.
    /// For wallpapers, the owner must be linked to Clerk.
    ///
    /// - Parameter req: An administrator request containing the resource and assignment.
    /// - Returns: The permanent audit record, committed with the ownership assignment.
    ///
    /// - Important: Recovery does not transfer existing ownership or grant artist consent, and returns 409 if an owner is already assigned.
    func assign(req: Request) async throws -> OwnershipAssignmentDTOV1 {
        let actor = try Authorization.requireAdmin(req)
        let input = try req.content.decode(OwnershipRecoveryRequestDTOV1.self)
        guard let kind = OwnershipResourceKind(rawValue: try req.parameters.require("kind")) else {
            throw Abort(.badRequest, reason: "Kind must be wallpaper or collection")
        }
        guard let resourceID = req.parameters.get("resourceID", as: UUID.self) else { throw Abort(.badRequest) }
        let reason = input.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty, reason.count <= 4000 else { throw Abort(.badRequest) }
        do {
            return try await req.db.transaction { db in
                guard let owner = try await User.find(input.ownerID, on: db) else {
                    throw Abort(.notFound, reason: "Owner not found")
                }
                if kind == .wallpaper && owner.clerkID?.isEmpty != false {
                    throw Abort(.conflict, reason: "The selected owner must finish account registration first")
                }
                switch kind {
                case .wallpaper:
                    // Lock only an unclaimed row until this assignment and its audit commit.
                    try await Wallpaper.query(on: db).filter(\.$id == resourceID)
                        .filter(\.$ownerID == nil).set(\.$ownerID, to: nil).update()
                    guard let wall = try await Wallpaper.find(resourceID, on: db) else { throw Abort(.notFound) }
                    guard wall.ownerID == nil else { throw Abort(.conflict, reason: "Resource already has an owner") }
                    wall.ownerID = input.ownerID
                    try await wall.save(on: db)
                case .collection:
                    try await WallpaperCollection.query(on: db).filter(\.$id == resourceID)
                        .filter(\.$ownerID == nil).set(\.$ownerID, to: nil).update()
                    guard let collection = try await WallpaperCollection.find(resourceID, on: db) else { throw Abort(.notFound) }
                    guard collection.ownerID == nil else { throw Abort(.conflict, reason: "Resource already has an owner") }
                    collection.ownerID = input.ownerID
                    try await collection.save(on: db)
                }
                let audit = OwnershipAssignment(kind: kind, resourceID: resourceID, ownerID: input.ownerID,
                                                actorID: try actor.requireID(), reason: reason)
                try await audit.create(on: db)
                return OwnershipAssignmentDTOV1(audit)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            // If the owner was deleted after validation, the foreign key
            // rolls back both the assignment and its audit.
            throw Abort(.conflict, reason: "Ownership could not be assigned. Refresh the resource and try again")
        }
    }
}
