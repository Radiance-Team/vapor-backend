import Foundation
import Vapor
import Fluent
import JWT
import JWTKit

struct ClerkClaims: JWTPayload {
    var sub: String
    var iss: String
    var id: String { sub }
    var exp: ExpirationClaim

    func verify(using algorithm: some JWTAlgorithm) throws {
        try exp.verifyNotExpired()
    }
}

struct Authenticator: AsyncBearerAuthenticator {
    enum Errors: Error {
        case userNotFound
    }
    
    func authenticate(bearer: BearerAuthorization, for request: Request) async throws {
        // Nested route authenticators must retain an already verified impersonation.
        if request.auth.has(AdminImpersonation.self) { return }
        if bearer.token.hasPrefix("sk_") {
            try await handleAPIKeyAuth(bearer: bearer, for: request)
            return
        }
        
        try await handleClerkAuth(bearer: bearer, for: request)
    }
    
    private func handleAPIKeyAuth(bearer: BearerAuthorization, for request: Request) async throws {
        let key = try await User.AccessKey.query(on: request.db)
        .filter(\.$keyHash == User.AccessKey.generateHash(from: bearer.token))
        .first()
        
        guard let key else {
            throw Abort(.unauthorized, reason: "No User was found for this API key.")
        }
        
        try await key.$user.load(on: request.db)
        let user = try await key.$user.get(on: request.db)
        
        guard let clerkID = user.clerkID, !clerkID.isEmpty else {
            throw Abort(.unauthorized, reason: "This account must finish registration before using an API key")
        }
        guard user.isTeamMember else {
            throw Abort(.unauthorized, reason: "API keys are only available to team members")
        }
        
        try await validateAdminAccess(for: request, with: clerkID)
        guard try await !didImpersonateFromAdmin(for: request, adminUserID: clerkID) else { return }
        request.auth.login(user)
    }
    
    private func handleClerkAuth(bearer: BearerAuthorization, for request: Request) async throws {
        let claims: ClerkClaims
        do {
            claims = try await Self.verifyClerkToken(bearer.token, on: request)
        } catch {
            throw Abort(.unauthorized, reason: "Please sign in again.")
        }
        // Provision only the verified caller, never an impersonation target.
        let user = try await ClerkProvisioning.resolve(subject: claims.id, on: request)
        try await validateAdminAccess(for: request, with: claims.id)
        guard try await !didImpersonateFromAdmin(for: request, adminUserID: claims.id) else { return }
        request.auth.login(user)
    }
    
    private func validateAdminAccess(for request: Request, with id: String) async throws {
        guard request.url.path.split(separator: "/").prefix(2).elementsEqual(["v1", "admin"]) else { return }
        guard let admin = try await User.query(on: request.db).filter(\.$clerkID == id).first(),
              admin.isAdmin else { throw Abort(.forbidden) }
    }

    private func didImpersonateFromAdmin(for request: Request, adminUserID: String) async throws -> Bool {
        guard request.url.path.split(separator: "/").prefix(2).elementsEqual(["v1", "admin"]) else { return false }
        let clerkID = request.parameters.get("impersonatedUserID")
        let backendID = request.parameters.get("impersonatedBackendUserID")
        guard clerkID != nil || backendID != nil else { return false }
        try await validateAdminAccess(for: request, with: adminUserID)
        guard let admin = try await User.query(on: request.db).filter(\.$clerkID == adminUserID).first() else {
            throw Errors.userNotFound
        }
        let user: User?
        if let backendID {
            guard let id = UUID(uuidString: backendID) else { throw Abort(.badRequest, reason: "Invalid user ID") }
            user = try await User.find(id, on: request.db)
        } else if let clerkID {
            user = try await User.query(on: request.db).filter(\.$clerkID == clerkID).first()
        } else { return false }
        guard let user else { throw Errors.userNotFound }
        request.auth.login(AdminImpersonation(administrator: admin))
        request.auth.login(user)
        return true
    }

    /// Verifies a Clerk JWT against the configured issuer.
    ///
    /// - Parameters:
    ///   - token: The complete bearer JWT.
    ///   - req: The request whose HTTP client loads the issuer's signing keys.
    /// - Returns: Claims with a verified signature and expiration, matching issuer, and nonempty subject.
    /// - Throws: Configuration, key-fetch, JWT-validation, or HTTP 401 identity errors.
    /// - Note: This does not log in or provision a backend profile.
    static func verifyClerkToken(_ token: String, on req: Request) async throws -> ClerkClaims {
        let issuer = Environment.get("CLERK_ISSUER") ?? "https://clerk.radiancewallpapers.com"
        guard let url = URL(string: issuer), url.scheme == "https", url.host != nil,
              url.query == nil, url.fragment == nil else {
            throw Abort(.internalServerError, reason: "Sign-in is temporarily unavailable")
        }
        // Each verification uses only this issuer's keys, never a global pool of development keys.
        let jwks = try await req.client.get(URI(string: issuer + "/.well-known/jwks.json")).content.decode(JWKS.self)
        let keys = JWTKeyCollection()
        try await keys.add(jwks: jwks)
        let claims = try await keys.verify(token, as: ClerkClaims.self)
        guard claims.iss == issuer, !claims.sub.isEmpty else { throw Abort(.unauthorized) }
        return claims
    }
}

/// Retains the authenticated administrator while `User` represents the acting user.
struct AdminImpersonation: Authenticatable {
    let administrator: User
}
