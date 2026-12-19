@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Catalog names", .serialized)
struct V1CatalogNameTests {
    private let invalidNameFields = [
        "", "\"name\":null,", "\"name\":\"\",", "\"name\":\" \\t\\r\\n\\u00a0\\u2003\\u3000\","
    ]
    private let blankQueries = ["name=", "name=%20%09%0D%0A%C2%A0%E2%80%83%E3%80%80"]
    private let imageFields = "\"imageURL\":\"https://example.com/art.png\",\"proxyImageURL\":\"https://example.com/thumb.png\""

    @Test("Collection writes require nonblank names and leave rejected updates unchanged")
    func collections() async throws {
        try await withBackendApp { app in
            let (_, token) = try await user(on: app)
            for nameField in invalidNameFields {
                try await request(.POST, "v1/collections", json: "{\(nameField)\"isExclusive\":false,\"artists\":[]}",
                                  token: token, app: app, status: .badRequest)
            }
            #expect(try await WallpaperCollection.query(on: app.db).count() == 0)

            let id = UUID()
            try await request(.POST, "v1/collections",
                              json: "{\"id\":\"\(id)\",\"name\":\"Original\",\"isExclusive\":false,\"artists\":[]}",
                              token: token, app: app)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            collection.isApproved = true
            collection.reviewState = .approved
            try await collection.save(on: app.db)
            let eventCount = try await ModerationEvent.query(on: app.db).count()
            let timestamp = try await WallpaperCollection.find(id, on: app.db)?.lastUpdateDate
            for nameField in invalidNameFields {
                try await request(.PUT, "v1/collections/\(id)", json: "{\(nameField)\"isExclusive\":false,\"artists\":[]}",
                                  token: token, app: app, status: .badRequest)
            }
            let unchanged = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(unchanged.name == "Original")
            #expect(unchanged.isApproved)
            #expect(unchanged.lastUpdateDate == timestamp)
            #expect(try await ModerationEvent.query(on: app.db).count() == eventCount)

            try await request(.PUT, "v1/collections/\(id)",
                              json: "{\"name\":\"  夜空 🌌  \",\"isExclusive\":false,\"artists\":[]}", token: token, app: app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.name == "  夜空 🌌  ")
        }
    }

    @Test("Wallpaper writes reject blank names before uploads and preserve names when updates omit them")
    func wallpapers() async throws {
        try await withBackendApp { app in
            let (owner, token) = try await user(on: app)
            let ownerID = try owner.requireID()
            for nameField in invalidNameFields {
                try await request(.POST, "v1/wallpapers/url",
                                  json: "{\(nameField)\(imageFields),\"artistIDs\":[\"\(ownerID)\"]}",
                                  token: token, app: app, status: .badRequest)
                try await request(.POST, "v1/collections",
                                  json: "{\"name\":\"Collection\",\"isExclusive\":false,\"artists\":[],"
                                    + "\"wallpapers\":[{\(nameField)\(imageFields)}]}",
                                  token: token, app: app, status: .badRequest)
            }
            for query in [""] + blankQueries {
                try await request(.POST, "v1/wallpapers?artistIDs=\(ownerID)&\(query)",
                                  token: token, app: app, status: .badRequest)
            }
            #expect(try await Wallpaper.query(on: app.db).count() == 0)
            #expect(try await WallpaperCollection.query(on: app.db).count() == 0)
            #expect(try await UploadAsset.query(on: app.db).count() == 0)

            try await request(.POST, "v1/wallpapers/url",
                              json: "{\"name\":\"  Original 🌌  \",\(imageFields),\"artistIDs\":[\"\(ownerID)\"]}",
                              token: token, app: app)
            let wall = try #require(try await Wallpaper.query(on: app.db).first())
            let id = try wall.requireID()
            let timestamp = wall.lastUpdateDate
            for nameField in invalidNameFields.dropFirst(2) {
                try await request(.PUT, "v1/wallpapers/url/\(id)", json: "{\(nameField)\"tags\":[\"changed\"]}",
                                  token: token, app: app, status: .badRequest)
            }
            for query in blankQueries {
                try await request(.PUT, "v1/wallpapers/\(id)?\(query)&replaceImage=true",
                                  token: token, app: app, status: .badRequest)
            }
            let unchanged = try #require(try await Wallpaper.find(id, on: app.db))
            #expect(unchanged.name == "  Original 🌌  ")
            #expect(unchanged.tags.isEmpty)
            #expect(unchanged.lastUpdateDate == timestamp)
            #expect(try await UploadAsset.query(on: app.db).count() == 0)

            for json in ["{}", "{\"name\":null}"] {
                try await request(.PUT, "v1/wallpapers/url/\(id)", json: json, token: token, app: app)
                #expect(try await Wallpaper.find(id, on: app.db)?.name == "  Original 🌌  ")
            }
            try await request(.PUT, "v1/wallpapers/\(id)?tags=updated", token: token, app: app)
            #expect(try await Wallpaper.find(id, on: app.db)?.name == "  Original 🌌  ")
            try await request(.PUT, "v1/wallpapers/url/\(id)", json: "{\"name\":\"  夜空 🌌  \"}", token: token, app: app)
            #expect(try await Wallpaper.find(id, on: app.db)?.name == "  夜空 🌌  ")
            try await request(.PUT, "v1/wallpapers/\(id)?name=%20%20Updated%20%20", token: token, app: app)
            #expect(try await Wallpaper.find(id, on: app.db)?.name == "  Updated  ")
        }
    }

    private func user(on app: Application) async throws -> (User, String) {
        let user = User(clerkID: "names_" + UUID().uuidString, name: "Owner",
                        imageURL: URL(string: "https://example.com/avatar.png")!, color: "blue", isTeamMember: true)
        try await user.create(on: app.db)
        let token = "sk_" + UUID().uuidString
        let key = try User.AccessKey(name: "Test", key: token)
        key.$user.id = try user.requireID()
        try await key.create(on: app.db)
        return (user, token)
    }

    private func request(_ method: HTTPMethod, _ path: String, json: String? = nil,
                         token: String, app: Application, status: HTTPStatus = .ok) async throws {
        try await app.testing().test(method, path, beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            if let json {
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: json)
            } else {
                $0.body = ByteBuffer(string: "P3\n1 1\n255\n255 0 0\n")
            }
        }, afterResponse: { response in
            #expect(response.status == status, "\(method) \(path): \(response.body.string)")
        })
    }
}
