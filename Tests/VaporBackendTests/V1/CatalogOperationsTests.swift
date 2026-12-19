@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Catalog moderation and deletion", .serialized)
struct V1CatalogOperationsTests {
    private let fixture = ImportedUserFixture()

    @Test("Moderation controls public visibility and retains rejected artwork and audit history")
    func moderationLifecycle() async throws {
        try await fixture.withApp { app in
            let (owner, ownerToken) = try await user("owner", on: app)
            let (moderator, moderatorToken) = try await user("moderator", role: .moderator, on: app)
            let wall = try await wallpaper(owner: owner, on: app)
            let id = UUID()
            try await createCollection(id: id, wallpapers: [wall], token: ownerToken, on: app)
            let path = "v1/collections/\(id)"
            try await request(.GET, "v1/collections/queue", expected: .unauthorized, on: app)
            try await request(.GET, "v1/collections/queue", token: ownerToken, expected: .forbidden, on: app)
            try await request(.GET, "\(path)/manage", token: ownerToken, expected: .ok, on: app)
            try await request(.GET, path, expected: .notFound, on: app)
            try await request(.GET, "v1/wallpapers/\(wall.requireID())", expected: .notFound, on: app)
            try await app.testing().test(.GET, "v1/collections/queue", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: moderatorToken)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode([WallpaperCollectionDTOV1].self).map(\.id) == [id])
            })
            try await request(.POST, "\(path)/approve", token: ownerToken, expected: .forbidden, on: app)
            try await request(.POST, "\(path)/approve", token: moderatorToken, expected: .ok, on: app)
            try await request(.GET, path, expected: .ok, on: app)
            try await request(.GET, "v1/wallpapers/\(wall.requireID())", expected: .ok, on: app)
            for reason in ["", "  \n  "] {
                try await reject(id: id, reason: reason, token: moderatorToken, expected: .badRequest, on: app)
                #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == true)
            }
            try await reject(id: id, reason: "Needs revision", token: moderatorToken, expected: .noContent, on: app)
            #expect(try await Wallpaper.find(wall.id, on: app.db) != nil)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.reviewState == .rejected)
            try await request(.GET, path, expected: .notFound, on: app)
            for route in ["v1/wallpapers", "v1/wallpapers/search?q=hidden"] {
                try await app.testing().test(.GET, route) { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(Page<WallpaperDTOV1>.self).metadata.total == 0)
                }
            }
            try await app.testing().test(.GET, "\(path)/history", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: ownerToken)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let history = try response.content.decode([ModerationEventDTOV1].self)
                #expect(history.contains { $0.action == .submitted && $0.actorID == owner.id })
                #expect(history.contains { $0.action == .approved && $0.actorID == moderator.id })
                #expect(history.contains { $0.action == .rejected && $0.actorID == moderator.id && $0.reason == "Needs revision" })
            })
        }
    }

    @Test("Moderators can edit metadata without receiving ownership or destructive rights")
    func moderatorEdits() async throws {
        try await fixture.withApp { app in
            let (owner, _) = try await user("owner", on: app)
            let (moderator, token) = try await user("moderator", role: .moderator, on: app)
            let wall = try await wallpaper(owner: owner, on: app)
            let collection = try await self.collection(owner: owner, wallpaper: wall, on: app)
            let id = try collection.requireID()
            try await app.testing().test(.PUT, "v1/collections/\(id)", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: "{\"name\":\"Edited\",\"isExclusive\":false,\"artists\":[],\"isApproved\":true}")
            }, afterResponse: { #expect($0.status == .ok) })
            try await app.testing().test(.PUT, "v1/wallpapers/url/\(wall.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(WallpaperUpdateWithURLDTOV1(name: "Edited artwork"))
            }, afterResponse: { #expect($0.status == .ok) })
            let saved = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(saved.name == "Edited" && !saved.isApproved)
            #expect(saved.ownerID == owner.id)
            #expect(try await Wallpaper.find(wall.id, on: app.db)?.ownerID == owner.id)
            try await request(.DELETE, "v1/collections/\(id)", token: token, expected: .forbidden, on: app)
            try await request(.DELETE, "v1/wallpapers/\(wall.requireID())", token: token, expected: .forbidden, on: app)
            #expect(try await ModerationEvent.query(on: app.db).filter(\.$actorID == moderator.requireID())
                .filter(\.$action == .edited).count() == 1)
        }
    }

    @Test("Invalid nested creation rolls back the collection and every new wallpaper")
    func atomicCreation() async throws {
        try await withBackendApp { app in
            let (_, token) = try await user("owner", on: app)
            let id = UUID()
            try await app.testing().test(.POST, "v1/collections", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: """
                {"id":"\(id)","name":"Rollback","isExclusive":false,"artists":[],"wallpapers":[
                  {"name":"Valid","imageURL":"https://example.com/image.png","proxyImageURL":"https://example.com/thumb.png"},
                  {}]}
                """)
            }, afterResponse: { #expect($0.status == .badRequest) })
            #expect(try await WallpaperCollection.find(id, on: app.db) == nil)
            #expect(try await Wallpaper.query(on: app.db).count() == 0)
            #expect(try await WallpaperCollectionWallpaperPivot.query(on: app.db).count() == 0)
            #expect(try await ModerationEvent.query(on: app.db).count() == 0)
        }
    }

    @Test("Deletion and remote cleanup intent commit together and retain shared images and unrelated roots")
    func deletionLifecycle() async throws {
        try await fixture.withApp { app in
            let (owner, token) = try await user("owner", on: app)
            let wall = try await wallpaper(owner: owner, on: app)
            let collection = try await self.collection(owner: owner, wallpaper: wall, on: app)
            let parent = try await self.collection(owner: owner, wallpaper: wall, on: app)
            let id = try collection.requireID(), wallID = try wall.requireID()
            let asset = UploadAsset(ownerID: try owner.requireID())
            asset.state = .ready
            try await asset.create(on: app.db)
            wall.imageURL = URL(string: "https://imagedelivery.net/test/\(asset.providerID)/public")!
            try await wall.save(on: app.db)
            for mapping in [
                FirebaseDocumentMapping(kind: .collection, entityID: id, documentID: "deleted-parent"),
                FirebaseDocumentMapping(kind: .collection, entityID: try parent.requireID(), documentID: "retained-parent"),
                FirebaseDocumentMapping(kind: .wallpaper, entityID: wallID, documentID: "shared-art"),
                FirebaseDocumentMapping(kind: .collection, entityID: UUID(), documentID: "unrelated-root")
            ] { try await mapping.create(on: app.db) }
            app.databases.middleware.use(FailCatalogDeletionIntent())
            try await request(.DELETE, "v1/collections/\(id)", token: token, expected: .serviceUnavailable, on: app)
            app.databases.middleware.clear()
            #expect(try await WallpaperCollection.find(id, on: app.db) != nil)
            #expect(try await collection.$wallpapers.get(on: app.db).map(\.id) == [wall.id])
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            try await request(.DELETE, "v1/collections/\(id)", token: token, expected: .noContent, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db) == nil)
            #expect(try await Wallpaper.find(wallID, on: app.db) != nil)
            #expect(try await UploadAsset.find(asset.id, on: app.db)?.state == .ready)
            let collectionDeletes = try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .collection).all()
            #expect(Set(collectionDeletes.flatMap(\.deletePaths)) == [
                "Collections/deleted-parent", "Collections/deleted-parent/Wallpapers/shared-art",
                "QueuedCollections/deleted-parent", "QueuedCollections/deleted-parent/Wallpapers/shared-art"
            ])
            try await request(.DELETE, "v1/wallpapers/\(wallID)", token: token, expected: .noContent, on: app)
            #expect(try await Wallpaper.find(wallID, on: app.db) == nil)
            #expect(try await WallpaperCollection.find(parent.id, on: app.db) != nil)
            #expect(try await UploadAsset.find(asset.id, on: app.db)?.state == .ready)
            let wallpaperDeletes = try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .wallpaper)
                .filter(\.$operation == .delete).all()
            #expect(Set(wallpaperDeletes.flatMap(\.deletePaths)) == [
                "Collections/retained-parent/Wallpapers/shared-art", "QueuedCollections/retained-parent/Wallpapers/shared-art"
            ])
        }
    }

    @Test("Owners cannot delete shared credit; withdrawal retains edit rights and requires renewed credit consent")
    func sharedCredit() async throws {
        try await fixture.withApp { app in
            let (owner, token) = try await user("owner", on: app)
            let (artist, artistToken) = try await user("credited", on: app)
            let wall = try await wallpaper(owner: owner, on: app)
            try await wall.$artists.attach(artist, on: app.db)
            let collection = try await self.collection(owner: owner, wallpaper: wall, on: app)
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try artist.requireID(),
                                           collectionID: try collection.requireID(), permissions: [.edit, .credit])
            grant.acceptedAt = .now
            try await grant.create(on: app.db)
            let path = "v1/wallpapers/\(try wall.requireID())"
            try await request(.DELETE, path, token: token, expected: .conflict, on: app)
            try await request(.DELETE, "\(path)/credit", token: token, expected: .noContent, on: app)
            try await request(.DELETE, path, token: token, expected: .conflict, on: app)
            try await request(.DELETE, "\(path)/credit", token: artistToken, expected: .noContent, on: app)
            #expect(try await Wallpaper.find(wall.id, on: app.db) != nil)
            #expect(try await wall.$artists.get(on: app.db).isEmpty)
            let retainedGrant = try #require(try await CollaborationGrant.find(grant.id, on: app.db))
            #expect(retainedGrant.permissions == [.edit])
            #expect(retainedGrant.acceptedAt != nil && retainedGrant.revokedAt == nil)
            try await request(.GET, "v1/collections/\(collection.requireID())/manage", token: artistToken, expected: .ok, on: app)
            try await app.testing().test(.PUT, "v1/wallpapers/url/\(wall.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(WallpaperUpdateWithURLDTOV1(artistIDs: [owner.requireID(), artist.requireID()]))
            }, afterResponse: { #expect($0.status == .forbidden) })
            try await request(.DELETE, path, token: token, expected: .noContent, on: app)
            #expect(try await WallpaperCollection.find(collection.id, on: app.db) != nil)
        }
    }

    @Test("Attribution and legacy publisher metadata do not confer ownership of unclaimed work")
    func explicitOwnership() async throws {
        try await withBackendApp { app in
            let (artist, token) = try await user("credited", on: app)
            let (publisher, publisherToken) = try await user("publisher", on: app)
            artist.authorizedPublishers = [try publisher.requireID()]
            try await artist.save(on: app.db)
            let wall = try await wallpaper(owner: artist, on: app)
            wall.ownerID = nil
            try await wall.save(on: app.db)
            let collection = try await self.collection(owner: artist, wallpaper: wall, on: app)
            collection.ownerID = nil
            try await collection.save(on: app.db)
            for key in [token, publisherToken] {
                try await request(.DELETE, "v1/wallpapers/\(wall.requireID())", token: key, expected: .forbidden, on: app)
                try await request(.DELETE, "v1/collections/\(collection.requireID())", token: key, expected: .forbidden, on: app)
            }
            let retainedWall = try #require(try await Wallpaper.find(wall.id, on: app.db))
            let retainedCollection = try #require(try await WallpaperCollection.find(collection.id, on: app.db))
            #expect(retainedWall.ownerID == nil && retainedWall.imageURL == wall.imageURL)
            #expect(retainedCollection.ownerID == nil)
        }
    }

    private func user(_ subject: String, role: AccessRole = .member, on app: Application) async throws -> (User, String) {
        let user = try await fixture.imported(app, clerkID: subject)
        user.accessRole = role
        try await user.save(on: app.db)
        return (user, try await fixture.key(for: user, on: app))
    }

    private func wallpaper(owner: User, on app: Application) async throws -> Wallpaper {
        let wall = Wallpaper(name: "Hidden", imageURL: URL(string: "https://example.com/image.png")!,
                             proxyImageURL: URL(string: "https://example.com/thumb.png")!, aiUse: "none",
                             tags: ["hidden"], keywords: [])
        wall.ownerID = try owner.requireID()
        try await wall.create(on: app.db)
        try await wall.$artists.attach(owner, on: app.db)
        return wall
    }

    private func collection(owner: User, wallpaper: Wallpaper, on app: Application) async throws -> WallpaperCollection {
        let collection = WallpaperCollection(name: "Published", isExclusive: false, aiUse: "none", tags: [], isApproved: true)
        collection.ownerID = try owner.requireID()
        collection.reviewState = .approved
        try await collection.create(on: app.db)
        try await collection.appendWallpaper(wallpaper, on: app.db)
        return collection
    }

    private func createCollection(id: UUID, wallpapers: [Wallpaper], token: String, on app: Application) async throws {
        let ids = try wallpapers.map { "{\"id\":\"\(try $0.requireID())\"}" }.joined(separator: ",")
        try await app.testing().test(.POST, "v1/collections", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            $0.headers.contentType = .json
            $0.body = ByteBuffer(string: "{\"id\":\"\(id)\",\"name\":\"Pending\",\"isExclusive\":false,\"artists\":[],\"wallpapers\":[\(ids)]}")
        }, afterResponse: { #expect($0.status == .ok) })
    }

    private func reject(id: UUID, reason: String, token: String, expected: HTTPStatus, on app: Application) async throws {
        try await app.testing().test(.POST, "v1/collections/\(id)/reject", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            try $0.content.encode(CollectionRejectionDTOV1(reason: reason))
        }, afterResponse: { #expect($0.status == expected) })
    }

    private func request(_ method: HTTPMethod, _ path: String, token: String? = nil, expected: HTTPStatus, on app: Application) async throws {
        try await app.testing().test(method, path, beforeRequest: {
            if let token { $0.headers.bearerAuthorization = .init(token: token) }
        }, afterResponse: { #expect($0.status == expected) })
    }
}

private struct FailCatalogDeletionIntent: AsyncModelMiddleware {
    func create(model: ReplicationOutbox, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        try await next.create(model, on: db)
        if model.operation == .delete, model.remoteRoot?.hasPrefix("QueuedCollections/") == true {
            throw Abort(.serviceUnavailable, reason: "Injected deletion intent failure")
        }
    }
}
