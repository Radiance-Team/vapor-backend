import Fluent
import Vapor

/// Resolves authenticated Clerk accounts to backend profiles.
enum ClerkProvisioning {
    struct ClerkUser: Decodable, Sendable {
        let id: String
        let firstName: String?
        let lastName: String?
        let imageUrl: String?
    }

    /// Finds or creates the backend profile for a verified Clerk subject.
    ///
    /// - Parameters:
    ///   - subject: The subject from a JWT already verified by the caller.
    ///   - req: The request providing a database and HTTP client.
    /// - Returns: The existing linked profile, or a newly provisioned member profile.
    /// - Throws: HTTP 503 if a new profile cannot be fetched from Clerk, or authentication and
    ///   database errors otherwise, including a creation conflict that remains after one retry.
    /// - Important: This does not verify the caller's JWT or prove ownership of an imported profile.
    static func resolve(subject: String, on req: Request) async throws -> User {
        if let existing = try await User.query(on: req.db).filter(\.$clerkID == subject).first() {
            return existing
        }
        guard let secret = Environment.get("CLERK_SECRET_KEY"), !secret.isEmpty else {
            throw Abort(.serviceUnavailable, reason: "Account setup is temporarily unavailable. Please retry.")
        }
        let identity = try await fetchIdentity(subject: subject, secret: secret, on: req)
        return try await provision(identity, on: req.db)
    }

    /// Looks up a Clerk account required for profile provisioning.
    ///
    /// - Parameters:
    ///   - subject: The verified Clerk subject to provision.
    ///   - secret: The tenant's Clerk Backend API key.
    ///   - req: The request whose HTTP client performs the lookup.
    /// - Returns: The matching Clerk identity.
    /// - Throws: HTTP 503 if the identity is missing or unavailable, or identity-validation errors otherwise.
    ///
    /// ## See Also
    /// - ``lookupIdentity(subject:secret:on:)``
    static func fetchIdentity(subject: String, secret: String, on req: Request) async throws -> ClerkUser {
        guard let identity = try await lookupIdentity(subject: subject, secret: secret, on: req) else {
            throw Abort(.serviceUnavailable, reason: "Account setup is temporarily unavailable. Please retry.")
        }
        return identity
    }

    /// Looks up an account in the configured Clerk tenant.
    ///
    /// - Parameters:
    ///   - subject: The Clerk account ID to inspect.
    ///   - secret: The tenant's Clerk Backend API key.
    ///   - req: The request whose HTTP client performs the lookup.
    /// - Returns: The matching Clerk identity, or `nil` when Clerk reports no such account.
    /// - Throws: HTTP 503 if the lookup is unavailable or undecodable, or HTTP 401 if the returned
    ///   identity differs from the requested subject.
    /// - Note: Finding an account does not establish ownership of a backend profile.
    static func lookupIdentity(subject: String, secret: String, on req: Request) async throws -> ClerkUser? {
        // Treat Clerk subjects as opaque path components so they cannot change the API route.
        guard let encoded = subject.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw Abort(.unauthorized)
        }
        let identity: ClerkUser
        do {
            let response = try await req.client.get(URI(string: "https://api.clerk.com/v1/users/" + encoded)) {
                $0.headers.bearerAuthorization = .init(token: secret)
            }
            if response.status == .notFound { return nil }
            guard response.status == .ok else { throw Abort(.serviceUnavailable) }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            identity = try response.content.decode(ClerkUser.self, using: decoder)
        } catch {
            // Return a retryable error without exposing upstream response details.
            throw Abort(.serviceUnavailable, reason: "Account setup is temporarily unavailable. Please retry.")
        }
        guard identity.id == subject else { throw Abort(.unauthorized) }
        return identity
    }

    /// Creates a member profile from a Clerk identity, or reuses its existing profile.
    ///
    /// - Parameters:
    ///   - identity: An account obtained from a verified Clerk lookup.
    ///   - database: The database in which to create or find the profile.
    /// - Returns: The linked profile. New profiles with missing or disallowed names use `Artist`.
    ///   Missing or invalid HTTPS avatars default to `about:blank`.
    /// - Throws: A database error, including a creation conflict that remains after one retry.
    /// - Note: New profiles have no team membership and a stored member role.
    ///   Environment-configured administrator subjects still receive administrative access.
    static func provision(_ identity: ClerkUser, on database: any Database) async throws -> User {
        // A unique-key race aborts PostgreSQL's transaction. Retry in a fresh transaction.
        for attempt in 0..<2 {
            do {
                return try await database.transaction { db in
                    if let existing = try await User.query(on: db).filter(\.$clerkID == identity.id).first() {
                        return existing
                    }
                    let name = [identity.firstName, identity.lastName].compactMap { $0 }
                        .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    let avatar = identity.imageUrl.flatMap(URL.init(string:))
                    let user = User(
                        clerkID: identity.id,
                        name: (try? ProfileName.validate(name)) ?? "Artist",
                        imageURL: avatar?.scheme == "https" ? avatar! : URL(string: "about:blank")!,
                        color: "primary"
                    )
                    try await user.create(on: db)
                    try await FirebaseReplication.enqueueNewUser(user, on: db)
                    return user
                }
            } catch let error as any DatabaseError where error.isConstraintFailure && attempt == 0 {
                continue
            }
        }
        throw Abort(.conflict, reason: "Account setup conflicted with another request. Please retry.")
    }
}
