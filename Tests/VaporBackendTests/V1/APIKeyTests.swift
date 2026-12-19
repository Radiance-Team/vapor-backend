@testable import VaporBackend
import Crypto
import Fluent
import JWTKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: API key lifecycle", .serialized)
struct V1APIKeyTests {
    private let fixture = ImportedUserFixture()

    @Test("Creation returns a usable secret once; listing and storage retain only metadata and a hash")
    func issueUseAndRevoke() async throws {
        try await withBackendApp { app in
            let owner = try await fixture.imported(app, clerkID: "key_owner")
            let bootstrap = try await fixture.key(for: owner, on: app)
            let response = try await app.testing().sendRequest(.POST, "v1/me/access-keys", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: bootstrap)
                try $0.content.encode(["name": "  Automation  "])
            })
            #expect(response.status == .ok)
            let created = try response.content.decode(APIKeyDTOV1.self)
            let token = try #require(created.key)
            let id = try #require(created.id)
            #expect(created.name == "Automation")
            #expect(token.hasPrefix("sk_"))
            #expect(created.displayPrefix == String(token.prefix(12)))
            let stored = try #require(try await User.AccessKey.find(id, on: app.db))
            let expectedHash = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
            #expect(stored.keyHash == expectedHash)
            #expect(stored.keyHash != token)
            #expect(stored.$user.id == owner.id)

            try await me(token: token, expected: .ok, ownerID: owner.id, on: app)
            try await app.testing().test(.GET, "v1/me/access-keys", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let keys = try response.content.decode([APIKeyDTOV1].self)
                #expect(keys.count == 2)
                #expect(keys.allSatisfy { $0.key == nil })
                #expect(keys.first { $0.id == id }?.name == "Automation")
                #expect(!response.body.string.contains(token))
                #expect(!response.body.string.contains(stored.keyHash))
            })
            try await app.testing().test(.DELETE, "v1/me/access-keys/\(id)", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: bootstrap)
            }, afterResponse: { #expect($0.status == .noContent) })
            try await me(token: token, expected: .unauthorized, on: app)
            try await me(token: bootstrap, expected: .ok, ownerID: owner.id, on: app)
            #expect(try await User.AccessKey.find(id, on: app.db) == nil)
        }
    }

    @Test("Keys are private to their owner and invalid creation cannot insert a credential")
    func ownershipAndValidation() async throws {
        try await withBackendApp { app in
            let owner = try await fixture.imported(app, clerkID: "key_owner")
            let other = try await fixture.imported(app, clerkID: "key_other")
            let token = try await fixture.key(for: owner, on: app)
            let otherToken = try await fixture.key(for: other, on: app)
            let otherKey = try #require(try await User.AccessKey.query(on: app.db)
                .filter(\.$user.$id == other.requireID()).first())
            try await app.testing().test(.GET, "v1/me/access-keys", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode([APIKeyDTOV1].self).count == 1)
                #expect(!response.body.string.contains(try otherKey.requireID()))
            })
            try await app.testing().test(.DELETE, "v1/me/access-keys/\(otherKey.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { #expect($0.status == .notFound) })
            for body in ["{}", "{\"name\":null}", "{\"name\":\" \\n \"}"] {
                try await app.testing().test(.POST, "v1/me/access-keys", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    $0.headers.contentType = .json
                    $0.body = ByteBuffer(string: body)
                }, afterResponse: { #expect($0.status == .badRequest) })
            }
            #expect(try await User.AccessKey.query(on: app.db).count() == 2)
            try await me(token: otherToken, expected: .ok, ownerID: other.id, on: app)
        }
    }

    @Test("Removing team membership or the Clerk link disables existing keys; public titles grant no privileges")
    func currentEligibility() async throws {
        try await withBackendApp { app in
            let owner = try await fixture.imported(app, clerkID: "key_owner")
            owner.roles = [.founder, .developer]
            try await owner.save(on: app.db)
            let token = try await fixture.key(for: owner, on: app)
            try await app.testing().test(.GET, "v1/collections/queue", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { #expect($0.status == .forbidden) })
            try await app.testing().test(.PUT, "v1/me?roles=founder", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { #expect($0.status == .forbidden) })
            try await app.testing().test(.PUT, "v1/admin/users/\(owner.requireID())/access", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(UserAccessRequestDTOV1(accessRole: .admin))
            }, afterResponse: { #expect($0.status == .forbidden) })
            let signer = try await TestClerkSigner.make()
            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { _ in
                    .init(headers: ["Content-Type": "application/json"], body: ByteBuffer(bytes: signer.jwks))
                }
            }
            let clerkToken = try await signer.keys.sign(ClerkClaims(sub: "key_owner",
                iss: Environment.get("CLERK_ISSUER") ?? "https://clerk.radiancewallpapers.com",
                exp: .init(value: .now.addingTimeInterval(600))), kid: "test")
            owner.isTeamMember = false
            try await owner.save(on: app.db)
            try await me(token: token, expected: .unauthorized, on: app)
            try await me(token: clerkToken, expected: .ok, ownerID: owner.id, on: app)
            let storedKey = try #require(try await User.AccessKey.query(on: app.db).first())
            for (method, path): (HTTPMethod, String) in [
                (.GET, "v1/me/access-keys"), (.POST, "v1/me/access-keys"),
                (.DELETE, "v1/me/access-keys/\(try storedKey.requireID())")
            ] {
                try await app.testing().test(method, path, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: clerkToken)
                    if method == .POST { try $0.content.encode(["name": "Forbidden"]) }
                }, afterResponse: { #expect($0.status == .forbidden) })
            }
            owner.isTeamMember = true
            try await owner.save(on: app.db)
            try await me(token: token, expected: .ok, ownerID: owner.id, on: app)
            owner.clerkID = nil
            try await owner.save(on: app.db)
            try await me(token: token, expected: .unauthorized, on: app)
            #expect(try await User.AccessKey.query(on: app.db).count() == 1)
            #expect(try await User.find(owner.id, on: app.db)?.accessRole == .member)
        }
    }

    private func me(token: String, expected: HTTPStatus, ownerID: UUID? = nil, on app: Application) async throws {
        try await app.testing().test(.GET, "v1/me", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
        }, afterResponse: { response async throws in
            #expect(response.status == expected)
            if expected == .ok { #expect(try response.content.decode(UserDTOV1.self).id == ownerID) }
        })
    }
}
