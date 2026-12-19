import Fluent
import FluentPostgresDriver
import Vapor

/// Serves audited links between imported backend profiles and verified Clerk accounts.
struct UserClerkLinkController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let link = routes.grouped(Authenticator()).grouped("admin", "users", ":userID", "clerk")
        link.get(use: get)
        link.put(use: set)
        link.get("history", use: history)
    }

    /// GET /v1/admin/users/:userID/clerk inspects the private identity link.
    func get(req: Request) async throws -> UserClerkLinkResponseDTOV1 {
        try Authorization.requireAdmin(req)
        let userID = try requireUserID(req)
        guard let user = try await User.find(userID, on: req.db) else { throw Abort(.notFound) }
        return try UserClerkLinkResponseDTOV1(user)
    }

    /// GET /v1/admin/users/:userID/clerk/history includes links for deleted profiles.
    func history(req: Request) async throws -> Page<UserClerkLinkDTOV1> {
        try Authorization.requireAdmin(req)
        let userID = try requireUserID(req)
        let page = try await UserClerkLink.query(on: req.db)
            .filter(\.$userID == userID).sort(\.$createdAt, .descending).paginate(for: req)
        return Page(items: page.items.map(UserClerkLinkDTOV1.init), metadata: page.metadata)
    }

    /// PUT /v1/admin/users/:userID/clerk links an imported profile to a verified Clerk account.
    ///
    /// Requires `clerkID` and a nonempty `reason`. Administrators must independently
    /// verify ownership of the imported profile. Clerk verification proves only that
    /// the supplied identity exists in the configured tenant.
    /// If the Clerk account already has a backend profile, including one linked by an earlier
    /// audit, that profile merges into the unlinked target and the new audit records its UUID.
    /// Repeating the same link succeeds, but replacing the target's identity returns 409.
    func set(req: Request) async throws -> UserClerkLinkResponseDTOV1 {
        let actor = try Authorization.requireAdmin(req)
        let userID = try requireUserID(req)
        let input = try req.content.decode(UserClerkLinkRequestDTOV1.self)
        let reason = input.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.clerkID.isEmpty, input.clerkID.utf8.count <= 255,
              input.clerkID.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !reason.isEmpty, reason.count <= 4000 else {
            throw Abort(.badRequest, reason: "Provide a nonempty Clerk ID and a reason of at most 4,000 characters")
        }
        guard let user = try await User.find(userID, on: req.db) else { throw Abort(.notFound) }
        if try isAlreadyLinked(user, to: input.clerkID) { return try UserClerkLinkResponseDTOV1(user) }
        guard let secret = Environment.get("CLERK_SECRET_KEY"), !secret.isEmpty else {
            throw Abort(.serviceUnavailable, reason: "Clerk account verification is temporarily unavailable")
        }
        // Network verification happens before taking database locks. Recheck state after locking.
        guard try await ClerkProvisioning.lookupIdentity(subject: input.clerkID, secret: secret, on: req) != nil else {
            throw Abort(.badRequest, reason: "This Clerk account does not exist in the configured tenant")
        }
        do {
            return try await req.db.transaction { db in
                let source = try await User.query(on: db).filter(\.$clerkID == input.clerkID).first()
                let sourceID = try source?.requireID()
                try await DatabaseRows.lock(User.self, ids: [userID] + [sourceID].compactMap { $0 }, on: db)
                guard let current = try await User.find(userID, on: db) else { throw Abort(.notFound) }
                if try isAlreadyLinked(current, to: input.clerkID) { return try UserClerkLinkResponseDTOV1(current) }
                let linked = try await User.query(on: db).filter(\.$clerkID == input.clerkID).first()
                guard linked?.id == sourceID else {
                    throw Abort(.conflict, reason: "The Clerk profile changed during linking. Refresh and try again")
                }
                // Credentials from an import must not become active when the owner links Clerk.
                try await User.AccessKey.query(on: db).filter(\.$user.$id == userID).delete()
                if let linked {
                    try await UserProfileMerge.merge(source: linked, into: current, on: db)
                }
                current.clerkID = input.clerkID
                // Keep the authenticated account's role, never activate an imported role.
                current.accessRole = linked?.accessRole ?? .member
                try await current.save(on: db)
                try await UserClerkLink(userID: userID, clerkID: input.clerkID,
                                        actorID: actor.requireID(), reason: reason,
                                        mergedUserID: sourceID).create(on: db)
                return try UserClerkLinkResponseDTOV1(current)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            // The unique Clerk ID constraint also arbitrates concurrent first-login provisioning.
            throw Abort(.conflict, reason: "Account linking conflicted with another operation. Refresh and try again")
        } catch let error as PSQLError where ["40001", "40P01"].contains(error.serverInfo?[.sqlState] ?? "") {
            throw Abort(.conflict, reason: "Account linking conflicted with another operation. Refresh and try again")
        }
    }

    private func requireUserID(_ req: Request) throws -> UUID {
        guard let id = req.parameters.get("userID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid user ID")
        }
        return id
    }

    private func isAlreadyLinked(_ user: User, to clerkID: String) throws -> Bool {
        guard let existing = user.clerkID, !existing.isEmpty else { return false }
        guard existing == clerkID else {
            throw Abort(.conflict, reason: "This profile already has a Clerk account; links cannot be replaced")
        }
        return true
    }
}
