@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Catalog compatibility", .serialized)
struct V1CatalogCompatibilityTests {
    @Test("Impersonated edits retain legacy image URLs and private associations while auditing the administrator")
    func legacyEditResponse() async throws {
        try await withBackendApp { app in
            let owner = User(clerkID: "user_artist", name: "Artist", imageURL: URL(string: "https://example.com/artist.png")!, color: "blue")
            let admin = User(clerkID: "user_admin", name: "Admin", imageURL: URL(string: "https://example.com/admin.png")!, color: "blue")
            admin.isTeamMember = true
            admin.accessRole = .admin
            for user in [owner, admin] { try await user.create(on: app.db) }
            let key = try User.AccessKey(name: "Test", key: "sk_compat_admin")
            key.$user.id = try admin.requireID()
            try await key.create(on: app.db)
            let imageURL = URL(string: "https://imagedelivery.net/legacy/old-upload/public")!
            let proxyURL = URL(string: "https://imagedelivery.net/legacy/old-upload/thumbnail")!
            let wallpaper = Wallpaper(lastUpdateDate: .now, name: "Original", imageURL: imageURL,
                                      proxyImageURL: proxyURL, aiUse: "none", tags: [], keywords: [])
            wallpaper.ownerID = try owner.requireID()
            try await wallpaper.create(on: app.db)
            try await wallpaper.$artists.attach(owner, on: app.db)
            let collection = WallpaperCollection(lastUpdateDate: .now, name: "Private draft", isExclusive: false, aiUse: "none", tags: [])
            collection.ownerID = try owner.requireID()
            collection.reviewState = .pending
            try await collection.create(on: app.db)
            try await collection.$wallpapers.attach(wallpaper, on: app.db)
            try await app.testing().test(.PUT, "v1/admin/user_artist/wallpapers/url/\(wallpaper.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_compat_admin")
                try $0.content.encode(WallpaperUpdateWithURLDTOV1(name: "Edited", imageURL: imageURL, proxyImageURL: proxyURL))
            }, afterResponse: { response in
                #expect(response.status == .ok)
                let dto = try response.content.decode(WallpaperDTOV1.self)
                #expect(dto.collections?.map(\.id) == [collection.id])
                #expect(dto.imageURL == imageURL)
            })
            #expect(try await Wallpaper.find(wallpaper.id, on: app.db)?.ownerID == owner.id)
            let event = try #require(try await ModerationEvent.query(on: app.db).first())
            #expect(event.actorID == admin.id)
            #expect(try await UploadAsset.query(on: app.db).count() == 0)
            try await app.testing().test(.GET, "v1/wallpapers/\(wallpaper.requireID())") {
                #expect($0.status == .notFound)
            }
        }
    }
}
