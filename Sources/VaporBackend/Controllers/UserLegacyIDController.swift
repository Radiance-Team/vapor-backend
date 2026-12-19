import Fluent
import FluentPostgresDriver
import Vapor

/// Serves explicit Firestore destination mappings for backend profiles.
struct UserLegacyIDController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let legacy = routes.grouped(Authenticator()).grouped("admin", "users", ":userID", "legacy-id")
        legacy.get(use: get)
        legacy.put(use: set)
    }

    /// GET /v1/admin/users/:userID/legacy-id returns the user's Firebase Team document ID, when mapped.
    ///
    /// ## Path Parameters
    /// - `userID`: The backend UUID of the profile to inspect.
    ///
    /// - Parameter req: An administrator request containing the profile ID.
    /// - Returns: ``UserLegacyIDResponseDTOV1`` with the backend UUID and optional `legacyID`.
    func get(req: Request) async throws -> UserLegacyIDResponseDTOV1 {
        try Authorization.requireAdmin(req)
        let userID = try requireUserID(req)
        guard try await User.find(userID, on: req.db) != nil else { throw Abort(.notFound) }
        let mapping = try await FirebaseDocumentMapping.query(on: req.db)
            .filter(\.$kind == .user).filter(\.$entityID == userID).first()
        return UserLegacyIDResponseDTOV1(id: userID, legacyID: mapping?.documentID)
    }

    /// PUT /v1/admin/users/:userID/legacy-id assigns an explicitly verified Firebase Team destination.
    ///
    /// Requires `legacyID`, a single document ID rather than a `Team/` path. No Clerk account is required.
    /// The administrator must verify the destination because this does not look it up in Firebase or match names.
    /// Repeating the same mapping is a no-op. Replacing it or using another user's destination returns 409.
    /// When replication is enabled, creation queues a profile update or reactivates retained blocked updates.
    func set(req: Request) async throws -> UserLegacyIDResponseDTOV1 {
        try Authorization.requireAdmin(req)
        let userID = try requireUserID(req)
        let input = try req.content.decode(UserLegacyIDRequestDTOV1.self)
        let legacyID = input.legacyID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FirebaseReplication.validDocumentID(legacyID),
              legacyID.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Abort(.badRequest, reason: "Provide a valid Firebase document ID of 1–1500 UTF-8 bytes, without a path")
        }
        do {
            return try await req.db.transaction { db in
                try await DatabaseRows.lock(User.self, id: userID, on: db)
                guard try await User.find(userID, on: db) != nil else { throw Abort(.notFound) }
                if let mapping = try await FirebaseDocumentMapping.query(on: db)
                    .filter(\.$kind == .user).filter(\.$entityID == userID).first() {
                    guard mapping.documentID == legacyID else {
                        throw Abort(.conflict, reason: "This user already has a Legacy ID; changing it requires migrating the existing Firebase document")
                    }
                    return UserLegacyIDResponseDTOV1(id: userID, legacyID: mapping.documentID)
                }
                guard try await FirebaseDocumentMapping.query(on: db)
                    .filter(\.$kind == .user).filter(\.$documentID == legacyID).first() == nil else {
                    throw Abort(.conflict, reason: "This Legacy ID is already assigned to another user")
                }
                try await FirebaseDocumentMapping(kind: .user, entityID: userID, documentID: legacyID).create(on: db)
                try await FirebaseReplication.enqueueUser(id: userID, on: db)
                return UserLegacyIDResponseDTOV1(id: userID, legacyID: legacyID)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "Legacy ID assignment conflicted with another operation. Refresh and try again")
        } catch let error as PSQLError where ["40001", "40P01"].contains(error.serverInfo?[.sqlState] ?? "") {
            throw Abort(.conflict, reason: "Legacy ID assignment conflicted with another operation. Refresh and try again")
        }
    }

    private func requireUserID(_ req: Request) throws -> UUID {
        guard let id = req.parameters.get("userID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid user ID")
        }
        return id
    }
}
