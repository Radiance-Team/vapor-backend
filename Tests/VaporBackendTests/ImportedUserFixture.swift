@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

/// Shared database and Clerk fixtures for the import lifecycle suites.
struct ImportedUserFixture {
    func withApp(
        respond: @escaping @Sendable (ClientRequest) async throws -> ClientResponse = ImportedUserFixture.clerkResponse,
        test: (Application) async throws -> Void
    ) async throws {
        let previous = Environment.get("CLERK_SECRET_KEY")
        let previousReplication = Environment.get("FIREBASE_REPLICATION_ENABLED")
        setenv("CLERK_SECRET_KEY", "test-only", 1)
        setenv("FIREBASE_REPLICATION_ENABLED", "true", 1)
        defer {
            if let previous { setenv("CLERK_SECRET_KEY", previous, 1) } else { unsetenv("CLERK_SECRET_KEY") }
            if let previousReplication {
                setenv("FIREBASE_REPLICATION_ENABLED", previousReplication, 1)
            } else {
                unsetenv("FIREBASE_REPLICATION_ENABLED")
            }
        }
        try await withBackendApp(respond: respond, test)
    }

    static func clerkResponse(_ request: ClientRequest) async throws -> ClientResponse {
        #expect(request.headers.bearerAuthorization?.token == "test-only")
        #expect(request.url.string.hasPrefix("https://api.clerk.com/v1/users/"))
        let subject = String(request.url.path.split(separator: "/").last ?? "").removingPercentEncoding ?? ""
        var response = ClientResponse()
        try response.content.encode(["id": subject, "first_name": "Clerk name"])
        return response
    }

    func imported(_ app: Application, clerkID: String? = nil) async throws -> User {
        let user = User(clerkID: clerkID, name: "Imported artist",
                        imageURL: URL(string: "https://example.com/imported.png")!, color: "blue",
                        roles: [.artist], isTeamMember: true)
        try await user.create(on: app.db)
        return user
    }

    func key(for user: User, on app: Application) async throws -> String {
        let token = "sk_" + UUID().uuidString
        let key = try User.AccessKey(name: "Test", key: token)
        key.$user.id = try user.requireID()
        try await key.create(on: app.db)
        return token
    }

    func admin(_ app: Application) async throws -> (User, String) {
        let user = try await imported(app, clerkID: "admin_subject")
        user.accessRole = .admin
        try await user.save(on: app.db)
        return (user, try await key(for: user, on: app))
    }

    func put(_ app: Application, userID: UUID, subject: String, token: String,
                     reason: String = "Verified migration mapping", expected: HTTPStatus = .ok) async throws {
        try await app.testing().test(.PUT, "v1/admin/users/\(userID)/clerk", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            try $0.content.encode(UserClerkLinkRequestDTOV1(clerkID: subject, reason: reason))
        }, afterResponse: { response async throws in
            #expect(response.status == expected)
            if expected == .ok {
                let link = try response.content.decode(UserClerkLinkResponseDTOV1.self)
                #expect(link.id == userID)
                #expect(link.clerkID == subject)
            }
        })
    }
}
