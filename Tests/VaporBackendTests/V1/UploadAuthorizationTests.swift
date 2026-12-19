@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Wallpaper upload authorization", .serialized)
struct V1UploadAuthorizationTests {
    private let image = ByteBuffer(string: "P3\n1 1\n255\n255 0 0\n")

    private func withApp(_ test: (Application, UploadAuthorizationServer) async throws -> Void) async throws {
        let names = ["CF_ACCOUNT_ID", "CF_API_KEY"]
        let previous = names.map { Environment.get($0) }
        setenv("CF_ACCOUNT_ID", "test-account", 1)
        setenv("CF_API_KEY", "test-only-not-a-credential", 1)
        defer {
            for (name, value) in zip(names, previous) {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        }
        let server = UploadAuthorizationServer()
        try await withBackendApp(respond: { try await server.respond($0) }) { app in
            try await test(app, server)
        }
    }

    private func user(_ role: AccessRole, on app: Application) async throws -> (User, String) {
        let user = User(clerkID: "upload_" + UUID().uuidString, name: role.rawValue,
                        imageURL: URL(string: "https://example.com/avatar.png")!, color: "blue",
                        roles: [.artist], isTeamMember: true, isVerifiedArtist: true)
        user.accessRole = role
        try await user.create(on: app.db)
        let token = "sk_" + UUID().uuidString
        let key = try User.AccessKey(name: "Test", key: token)
        key.$user.id = try user.requireID()
        try await key.create(on: app.db)
        return (user, token)
    }

    @Test("Members can upload their own wallpaper images")
    func memberUploads() async throws {
        try await withApp { app, server in
            let (member, token) = try await user(.member, on: app)
            try await app.testing().test(.POST, "v1/wallpapers?name=Member%20art&artistIDs=\(member.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.body = image
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let wallpaper = try response.content.decode(WallpaperDTOV1.self)
                #expect(wallpaper.ownerID == member.id)
            })
            #expect(await server.providerCalls == 1)
        }
    }

    @Test("Collection uploads check ownership and consent before contacting storage")
    func collectionUploads() async throws {
        try await withApp { app, server in
            let (owner, token) = try await user(.member, on: app)
            let (other, otherToken) = try await user(.member, on: app)
            let collection = WallpaperCollection(lastUpdateDate: .now, name: "Upload target", isExclusive: false,
                                                 aiUse: "none", tags: [], isApproved: true)
            collection.ownerID = try owner.requireID()
            try await collection.create(on: app.db)
            let collectionID = try collection.requireID()
            let path = "v1/collections/\(collectionID)/wallpapers?name=New&artistIDs=\(try owner.requireID())"
            try await app.testing().test(.POST, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: otherToken)
                $0.body = image
            }, afterResponse: { #expect($0.status == .forbidden) })
            try await app.testing().test(.POST, "\(path),\(other.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.body = image
            }, afterResponse: { #expect($0.status == .forbidden) })
            #expect(await server.providerCalls == 0)
            #expect(try await UploadAsset.query(on: app.db).count() == 0)
            try await app.testing().test(.POST, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.body = image
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let wallpaper = try response.content.decode(WallpaperDTOV1.self)
                #expect(wallpaper.ownerID == owner.id)
                #expect(wallpaper.collections?.compactMap(\.id) == [collectionID])
            })
            #expect(await server.providerCalls == 1)
            #expect(try await collection.$wallpapers.get(on: app.db).count == 1)
            #expect(try await WallpaperCollection.find(collectionID, on: app.db)?.isApproved == false)
        }
    }
}

private actor UploadAuthorizationServer {
    var providerCalls = 0

    func respond(_ request: ClientRequest) throws -> ClientResponse {
        guard request.url.host == "api.cloudflare.com" else { return .init(status: .unauthorized) }
        providerCalls += 1
        #expect(request.headers.bearerAuthorization?.token == "test-only-not-a-credential")
        #expect(request.method == .POST)
        #expect(request.timeout == .seconds(20))
        let body = try #require(request.body).string
        let idPart = try #require(body.components(separatedBy: "name=\"id\"\r\n\r\n").dropFirst().first)
        let id = try #require(idPart.components(separatedBy: "\r\n").first)
        #expect(!id.isEmpty)
        let json = try JSONSerialization.data(withJSONObject: [
            "success": true, "errors": [], "result": [
                "id": id, "filename": "test.jpg", "requireSignedURLs": false,
                "variants": ["https://imagedelivery.net/test/\(id)/public", "https://imagedelivery.net/test/\(id)/thumbnail"]
            ]
        ])
        return .init(headers: ["Content-Type": "application/json"], body: ByteBuffer(bytes: json))
    }
}
