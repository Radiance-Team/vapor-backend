import Vapor

/// Checks private API permissions for authenticated requests.
enum Authorization {
    /// Returns the account responsible for administrative actions and audit history.
    ///
    /// - Parameter req: An authenticated request, optionally impersonating another profile.
    /// - Returns: The original administrator during impersonation, or the authenticated user otherwise.
    /// - Throws: An authentication error when no user is signed in.
    static func actor(for req: Request) throws -> User {
        try req.auth.get(AdminImpersonation.self)?.administrator ?? req.auth.require(User.self)
    }

    /// Requires the acting profile to be eligible to manage API keys.
    ///
    /// - Parameter req: A request authenticated as the profile whose keys are being managed.
    /// - Returns: The acting user, including during administrator impersonation.
    /// - Throws: An authentication error, or HTTP 403 if the user lacks team membership or a Clerk link.
    static func requireAPIKeyOwner(_ req: Request) throws -> User {
        // Keys belong to the acting user, including under administrator impersonation.
        let user = try req.auth.require(User.self)
        guard user.isTeamMember else {
            throw Abort(.forbidden, reason: "API keys are only available to team members")
        }
        guard let clerkID = user.clerkID, !clerkID.isEmpty else {
            throw Abort(.forbidden, reason: "This account must finish registration before managing API keys")
        }
        return user
    }

    /// Requires moderator or administrator access.
    ///
    /// - Parameter req: The authenticated request to authorize.
    /// - Returns: The authorizing account, retaining the original administrator during impersonation.
    /// - Throws: An authentication error or HTTP 403 when the required role is absent.
    @discardableResult
    static func requireModerator(_ req: Request) throws -> User {
        let user = try actor(for: req)
        guard user.isModerator else { throw Abort(.forbidden) }
        return user
    }

    /// Requires administrator access.
    ///
    /// - Parameter req: The authenticated request to authorize.
    /// - Returns: The authorizing account, retaining the original administrator during impersonation.
    /// - Throws: An authentication error or HTTP 403 when the required role is absent.
    @discardableResult
    static func requireAdmin(_ req: Request) throws -> User {
        let user = try actor(for: req)
        guard user.isAdmin else { throw Abort(.forbidden) }
        return user
    }
}
