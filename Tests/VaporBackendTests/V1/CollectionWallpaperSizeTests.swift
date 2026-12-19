@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Collection wallpaper sizes", .serialized)
struct V1CollectionWallpaperSizeTests {
    @Test("Sizes persist through collection routes and match the iOS Firebase dictionary")
    func sizeLifecycle() async throws {
        try await withBackendApp { app in
            try await exerciseSize(app)
        }
    }

    private func exerciseSize(_ app: Application) async throws {
        let owner = User(clerkID: "test_" + UUID().uuidString, name: "Owner",
                         imageURL: URL(string: "https://example.com/image.png")!, color: "blue", isTeamMember: true)
        try await owner.create(on: app.db)
        let token = "sk_" + UUID().uuidString
        let key = try User.AccessKey(name: "Test", key: token)
        key.$user.id = try owner.requireID()
        try await key.create(on: app.db)
        let id = UUID()
        let size = WallpaperCollectionSizeDTOV1(width: 120.5, height: 240.25)
        let dto = WallpaperCollectionDTOV1(id: id, lastUpdateDate: nil, name: "Sized collection",
                                         isExclusive: false, artists: [], aiUse: nil, tags: nil,
                                         wallpapers: nil, isApproved: nil, collectionWallpaperSize: size)
        try await app.testing().test(.POST, "v1/collections", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            try $0.content.encode(dto)
        }, afterResponse: { response in
            #expect(response.status == .ok)
            let decoded = try response.content.decode(WallpaperCollectionDTOV1.self)
            #expect(decoded.collectionWallpaperSize == size)
        })
        let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
        #expect(collection.collectionWallpaperSize.toDTO() == size)
        #expect(try await collection.toDTONoWallpapers(for: app.db).collectionWallpaperSize == size)
        collection.isApproved = true
        try await collection.save(on: app.db)
        let projection = try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db)
        let fields = try #require(projection.documents.first?.fields["collection_wallpaper_size"]?.mapValue?.fields)
        #expect(fields["Width"]?.doubleValue == size.width)
        #expect(fields["Height"]?.doubleValue == size.height)
        let writes = try FirestoreReplicationTransport.writes(for: projection, prefix: "test")
        #expect(writes.first?.updateMask?.fieldPaths.contains("collection_wallpaper_size.Width") == true)
        #expect(writes.first?.updateMask?.fieldPaths.contains("collection_wallpaper_size.Height") == true)

        try await app.testing().test(.GET, "v1/collections/\(id)") { response in
            #expect(response.status == .ok)
            let decoded = try response.content.decode(WallpaperCollectionDTOV1.self)
            #expect(decoded.collectionWallpaperSize == size)
        }
        try await app.testing().test(.GET, "v1/collections") { response in
            let page = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
            #expect(page.items.first?.collectionWallpaperSize == size)
        }

        let updated = WallpaperCollectionSizeDTOV1(width: 100, height: 200)
        for extra in [",\"collectionWallpaperSize\":{\"width\":100,\"height\":200}", "", ",\"collectionWallpaperSize\":null"] {
            try await app.testing().test(.PUT, "v1/collections/\(id)", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: "{\"name\":\"Sized collection\",\"isExclusive\":false,\"artists\":[]\(extra)}")
            }, afterResponse: { response in
                #expect(response.status == .ok)
                let decoded = try response.content.decode(WallpaperCollectionDTOV1.self)
                #expect(decoded.collectionWallpaperSize == updated)
            })
            #expect(try await WallpaperCollection.find(id, on: app.db)?.collectionWallpaperSize.toDTO() == updated)
        }

        let legacy = WallpaperCollection(name: "Legacy collection", isExclusive: false, aiUse: "none", tags: [], isApproved: true)
        try await legacy.create(on: app.db)
        #expect(try await legacy.toDTO(for: app.db).collectionWallpaperSize == nil)
        let legacyProjection = try await FirebaseReplication.projection(kind: .collection, id: legacy.requireID(), on: app.db)
        #expect(legacyProjection.documents.count == 1)
        #expect(legacyProjection.documents.first?.fields["collection_wallpaper_size"] == nil)
    }
}
