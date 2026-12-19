@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Collection descriptions", .serialized)
struct V1CollectionDescriptionTests {
    @Test("Descriptions persist, appear in reads, respect edit access, and support older clients")
    func descriptionLifecycle() async throws {
        let previousReplication = Environment.get("FIREBASE_REPLICATION_ENABLED")
        setenv("FIREBASE_REPLICATION_ENABLED", "true", 1)
        defer {
            if let previousReplication {
                setenv("FIREBASE_REPLICATION_ENABLED", previousReplication, 1)
            } else {
                unsetenv("FIREBASE_REPLICATION_ENABLED")
            }
        }
        try await withBackendApp { app in
            try await exerciseDescription(app)
        }
    }

    private func user(_ app: Application, name: String) async throws -> (User, String) {
        let user = User(clerkID: "test_" + UUID().uuidString, name: name,
                        imageURL: URL(string: "https://example.com/image.png")!, color: "blue", isTeamMember: true)
        try await user.create(on: app.db)
        let token = "sk_" + UUID().uuidString
        let key = try User.AccessKey(name: "Test", key: token)
        key.$user.id = try user.requireID()
        try await key.create(on: app.db)
        return (user, token)
    }

    private func exerciseDescription(_ app: Application) async throws {
        let (owner, ownerToken) = try await user(app, name: "Owner")
        let (editor, editorToken) = try await user(app, name: "Editor")
        let (_, outsiderToken) = try await user(app, name: "Outsider")
        let id = UUID()
        let original = "  Mountain light 🌄\nAn artist’s collection.  "
        let dto = WallpaperCollectionDTOV1(id: id, lastUpdateDate: nil, name: "Mountains",
                                         isExclusive: false, artists: [], aiUse: nil, tags: nil,
                                         wallpapers: nil, isApproved: nil, description: original)
        try await app.testing().test(.POST, "v1/collections", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: ownerToken)
            try $0.content.encode(dto)
        }, afterResponse: { response in
            #expect(response.status == .ok)
            let decoded = try response.content.decode(WallpaperCollectionDTOV1.self)
            #expect(decoded.description == original)
        })
        let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
        #expect(collection.collectionDescription == original)
        #expect(try await collection.toDTONoWallpapers(for: app.db).description == original)
        try await app.testing().test(.GET, "v1/collections/\(id)/manage", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: ownerToken)
        }, afterResponse: { response in
            #expect(response.status == .ok)
            let decoded = try response.content.decode(WallpaperCollectionDTOV1.self)
            #expect(decoded.description == original)
        })
        try await app.testing().test(.GET, "v1/collections/mine", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: ownerToken)
        }, afterResponse: { response in
            #expect(response.status == .ok)
            let decoded = try response.content.decode([WallpaperCollectionDTOV1].self)
            #expect(decoded.first?.description == original)
        })
        collection.isApproved = true
        collection.reviewState = .approved
        try await collection.save(on: app.db)
        let publishedProjection = try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db)
        #expect(publishedProjection.documents.first?.fields["description"] == .string(original))
        try await app.testing().test(.GET, "v1/collections/\(id)") { response in
            #expect(response.status == .ok)
            let decoded = try response.content.decode(WallpaperCollectionDTOV1.self)
            #expect(decoded.description == original)
        }
        try await app.testing().test(.GET, "v1/collections") { response in
            #expect(response.status == .ok)
            let decoded = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
            #expect(decoded.items.first?.description == original)
        }

        func update(_ descriptionJSON: String?, token: String, expected: String, status: HTTPStatus = .ok) async throws {
            let extra = descriptionJSON.map { ",\"description\":\($0)" } ?? ""
            try await app.testing().test(.PUT, "v1/collections/\(id)", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: "{\"name\":\"Mountains\",\"isExclusive\":false,\"artists\":[]\(extra)}")
            }, afterResponse: { response in
                #expect(response.status == status)
                if status == .ok {
                    let decoded = try response.content.decode(WallpaperCollectionDTOV1.self)
                    #expect(decoded.description == expected)
                }
            })
            #expect(try await WallpaperCollection.find(id, on: app.db)?.collectionDescription == expected)
        }
        try await update("\"Unauthorized\"", token: outsiderToken, expected: original, status: .forbidden)
        #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == true)
        try await update("\"Updated description\"", token: ownerToken, expected: "Updated description")
        let updated = try #require(try await WallpaperCollection.find(id, on: app.db))
        #expect(!updated.isApproved)
        #expect(updated.reviewState == .pending)
        let projection = try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db)
        #expect(projection.documents.isEmpty)
        #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$entityID == id).count() > 0)
        try await app.testing().test(.GET, "v1/collections/\(id)") { response in
            #expect(response.status == .notFound)
        }
        try await update(nil, token: ownerToken, expected: "Updated description")
        try await update("null", token: ownerToken, expected: "Updated description")
        try await update("42", token: ownerToken, expected: "Updated description", status: .badRequest)

        let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try editor.requireID(),
                                       collectionID: id, permissions: [.edit])
        grant.acceptedAt = .now
        try await grant.create(on: app.db)
        try await update("\"Editor description\"", token: editorToken, expected: "Editor description")
        #expect(try await WallpaperCollection.find(id, on: app.db)?.reviewState == .draft)
        try await update("\"\"", token: ownerToken, expected: "")
        let cleared = try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db)
        #expect(cleared.documents.isEmpty)

        // A pre-description client can still create a collection without the new field.
        let legacyID = UUID()
        let legacy = WallpaperCollectionDTOV1(id: legacyID, lastUpdateDate: nil, name: "Legacy client",
                                            isExclusive: false, artists: [], aiUse: nil, tags: nil,
                                            wallpapers: nil, isApproved: nil)
        try await app.testing().test(.POST, "v1/collections", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: ownerToken)
            try $0.content.encode(legacy)
        }, afterResponse: { response in
            #expect(response.status == .ok)
            let decoded = try response.content.decode(WallpaperCollectionDTOV1.self)
            #expect(decoded.description == nil)
        })
        let legacyCollection = try #require(try await WallpaperCollection.find(legacyID, on: app.db))
        #expect(legacyCollection.collectionDescription == nil)
        let legacyProjection = try await FirebaseReplication.projection(kind: .collection, id: legacyID, on: app.db)
        #expect(legacyProjection.documents.isEmpty)
    }
}
