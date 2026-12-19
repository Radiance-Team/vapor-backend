@testable import VaporBackend
import Fluent
import JWTKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Owned image adapter integration", .serialized)
struct V1UploadIntegrationTests {
    @Test("Provisioned profiles own uploads; late completion stays deleted; account cleanup failures retry safely")
    func registrationAndFailedUpload() async throws {
        let names = ["CF_ACCOUNT_ID", "CF_API_KEY", "CLERK_ISSUER", "CLERK_SECRET_KEY"]
        let previous = names.map { Environment.get($0) }
        setenv("CF_ACCOUNT_ID", "test-account", 1)
        setenv("CF_API_KEY", "test-only-not-a-credential", 1)
        setenv("CLERK_ISSUER", "https://issuer.example.test", 1)
        setenv("CLERK_SECRET_KEY", "test-only-not-a-credential", 1)
        defer {
            for (name, value) in zip(names, previous) {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        }
        try await withBackendApp { app in
            let signer = try await TestClerkSigner.make()
            let claims = ClerkClaims(
                sub: "new-test-user",
                iss: "https://issuer.example.test",
                exp: .init(value: .now.addingTimeInterval(600))
            )
            let token = try await signer.keys.sign(claims, kid: "test")
            let server = ImageTestServer(database: app.db, jwks: signer.jwks)
            app.clients.use { app in TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { try await server.respond($0) } }
            try await app.testing().test(.GET, "v1/me", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { res in #expect(res.status == .ok) })
            // ImageMagick detects this tiny valid PPM even when the upload filename is generic.
            let bytes = ByteBuffer(string: "P3\n1 1\n255\n255 0 0\n")
            try await app.testing().test(.PUT, "v1/me?name=New%20Artist&color=blue&replaceImage=true", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
                req.body = bytes
            }, afterResponse: { res in #expect(res.status == .ok) })
            let user = try #require(try await User.query(on: app.db).filter(\.$clerkID == "new-test-user").first())
            let asset = try #require(try await UploadAsset.query(on: app.db).first())
            #expect(asset.ownerID == user.id)
            #expect(asset.state == .ready)
            #expect(UploadAssets.providerID(user.imageURL) == asset.providerID)
            #expect(await server.sawPersistedOwnerBeforeUpload)
            await server.retireNextUpload()
            try await app.testing().test(.PUT, "v1/me?replaceImage=true", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
                req.body = bytes
            }, afterResponse: { res in #expect(res.status == .conflict) })
            #expect(try await UploadAsset.query(on: app.db).filter(\.$state == .ready).count() == 1)
            #expect(try await UploadAsset.query(on: app.db).filter(\.$state == .deleted).count() == 1)
            await server.failNextUpload()
            try await app.testing().test(.PUT, "v1/me?replaceImage=true", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
                req.body = bytes
            }, afterResponse: { res in #expect(res.status == .badGateway) })
            let failed = try #require(try await UploadAsset.query(on: app.db).filter(\.$state == .uploading).first())
            #expect(failed.ownerID == user.id)
            #expect(!failed.providerID.isEmpty)
            // The same credential still resolves the durable profile after storage failure.
            try await app.testing().test(.GET, "v1/me", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { res in #expect(res.status == .ok) })
            // Recent outbound bytes keep an old registry entry ineligible for cleanup.
            failed.createdAt = .now.addingTimeInterval(-7200)
            try await failed.save(on: app.db)
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { res in #expect(res.status == .conflict) })
            failed.uploadStartedAt = .now.addingTimeInterval(-7200)
            try await failed.save(on: app.db)
            // Actual account route preserves the registered identity across cleanup failure.
            await server.failNextDeletion()
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { res in #expect(res.status == .badGateway) })
            #expect(try await User.find(user.id, on: app.db) != nil)
            #expect(try await User.find(user.id, on: app.db)?.imageURL.absoluteString == "about:blank")
            #expect(try await UploadAsset.query(on: app.db).filter(\.$state == .deleting).count() == 2)
            try await app.testing().test(.GET, "v1/me", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { res in #expect(res.status == .ok) })
            // A new upload also blocks the final deletion guard until resolved.
            let concurrent = UploadAsset(ownerID: try user.requireID())
            try await concurrent.create(on: app.db)
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { #expect($0.status == .conflict) })
            #expect(try await User.find(user.id, on: app.db) != nil)
            concurrent.state = .deleted
            try await concurrent.save(on: app.db)
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { res in #expect(res.status == .noContent) })
            #expect(try await User.find(user.id, on: app.db) == nil)
            #expect(try await UploadAsset.query(on: app.db).filter(\.$state != .deleted).count() == 0)
        }
    }
}

private actor ImageTestServer {
    let database: any Database
    let jwks: Data
    var sawPersistedOwnerBeforeUpload = false
    var fail = false
    var failDeletion = false
    var retireUpload = false
    init(database: any Database, jwks: Data) {
        self.database = database
        self.jwks = jwks
    }
    func failNextUpload() { fail = true }
    func failNextDeletion() { failDeletion = true }
    func retireNextUpload() { retireUpload = true }
    func respond(_ request: ClientRequest) async throws -> ClientResponse {
        var headers = HTTPHeaders()
        headers.contentType = .json
        if request.url.host == "issuer.example.test" {
            return .init(headers: headers, body: ByteBuffer(bytes: jwks))
        }
        if request.url.host == "api.clerk.com", request.method == .GET,
           request.url.path.removingPercentEncoding == "/v1/users/new-test-user" {
            #expect(request.headers.bearerAuthorization?.token == "test-only-not-a-credential")
            return .init(headers: headers, body: ByteBuffer(string: """
            {"id":"new-test-user","first_name":"New","last_name":"Artist","image_url":"https://example.com/avatar.png"}
            """))
        }
        if request.url.host == "api.cloudflare.com", request.method == .DELETE {
            let providerID = request.url.path.components(separatedBy: "/").last!
            guard let asset = try await UploadAsset.query(on: database).filter(\.$providerID == providerID).first(),
                  [UploadAsset.State.deleting, .deleted].contains(asset.state), try await User.find(asset.ownerID, on: database) != nil else {
                throw Abort(.internalServerError, reason: "Cleanup lost its owner or durable deleting state")
            }
            if failDeletion {
                failDeletion = false
                throw Abort(.badGateway)
            }
            return .init(headers: headers, body: ByteBuffer(string: "{\"success\":true}"))
        }
        guard request.url.host == "api.cloudflare.com", request.method == .POST,
              let body = request.body?.string,
              let part = body.components(separatedBy: "name=\"id\"\r\n\r\n").dropFirst().first,
              let providerID = part.components(separatedBy: "\r\n").first,
              let asset = try await UploadAsset.query(on: database).filter(\.$providerID == providerID).first(),
              asset.state == .uploading, asset.uploadStartedAt != nil, request.timeout == .seconds(20),
              try await User.find(asset.ownerID, on: database) != nil else {
            throw Abort(.internalServerError, reason: "Missing durable image owner before provider request")
        }
        #expect(UUID(uuidString: providerID) == nil)
        sawPersistedOwnerBeforeUpload = true
        if fail {
            fail = false
            return .init(status: .badRequest, headers: headers, body: ByteBuffer(string: "{\"success\":false,\"result\":null,\"errors\":[{\"code\":5411,\"message\":\"Invalid custom ID\"}]}"))
        }
        if retireUpload {
            retireUpload = false
            asset.state = .deleted
            try await asset.save(on: database)
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "success": true, "errors": [], "result": [
                "id": providerID, "filename": "test.jpg", "requireSignedURLs": false,
                "variants": ["https://imagedelivery.net/test/\(providerID)/public",
                             "https://imagedelivery.net/test/\(providerID)/thumbnail"]
            ]
        ])
        return .init(headers: headers, body: ByteBuffer(bytes: data))
    }
}
