@testable import VaporBackend
import Fluent
import JWTKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Clerk authentication", .serialized)
struct ClerkTokenTests {
    @Test("Only signed, unexpired tokens for the configured issuer and subject authenticate")
    func signedTokens() async throws {
        try await withBackendApp { app in
            let issuer = Environment.get("CLERK_ISSUER") ?? "https://clerk.radiancewallpapers.com"
            let signer = try await TestClerkSigner.make()
            let user = User(clerkID: "user_verified", name: "Artist", imageURL: URL(string: "about:blank")!, color: "blue")
            try await user.create(on: app.db)
            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                    #expect(request.url.string == issuer + "/.well-known/jwks.json")
                    return .init(headers: ["Content-Type": "application/json"], body: ByteBuffer(bytes: signer.jwks))
                }
            }
            let claims = ClerkClaims(sub: "user_verified", iss: issuer, exp: .init(value: .now.addingTimeInterval(600)))
            let token = try await signer.keys.sign(claims, kid: "test")
            try await app.testing().test(.GET, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(UserDTOV1.self).id == user.id)
            })
            var wrongIssuer = claims
            wrongIssuer.iss = "https://other-tenant.example.test"
            var expired = claims
            expired.exp = .init(value: .now.addingTimeInterval(-600))
            var emptySubject = claims
            emptySubject.sub = ""
            var invalidTokens: [String] = []
            for invalid in [wrongIssuer, expired, emptySubject] {
                invalidTokens.append(try await signer.keys.sign(invalid, kid: "test"))
            }
            invalidTokens.append(try await signer.keys.sign(MissingSubject(iss: issuer, exp: claims.exp), kid: "test"))
            let foreignSigner = try await TestClerkSigner.make()
            invalidTokens.append(try await foreignSigner.keys.sign(claims, kid: "test"))
            for invalid in invalidTokens {
                try await app.testing().test(.GET, "v1/me", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: invalid)
                }, afterResponse: { #expect($0.status == .unauthorized) })
            }
            #expect(try await User.query(on: app.db).count() == 1, "Rejected tokens must not provision accounts")
        }
    }
}

private struct MissingSubject: JWTPayload {
    let iss: String
    let exp: ExpirationClaim
    func verify(using algorithm: some JWTAlgorithm) throws { try exp.verifyNotExpired() }
}
