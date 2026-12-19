@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Collection wallpaper membership", .serialized)
struct V1CollectionMembershipTests {
    @Test("Links are independent, concurrent additions survive, and retries preserve approval and history")
    func independentLinks() async throws {
        try await withApp { app in
            let (owner, token) = try await user("owner", app: app)
            let first = try await collection("First", owner: owner, app: app)
            let second = try await collection("Second", owner: owner, app: app)
            let wallpaper = try await wall("Shared", owner: owner, app: app)
            let another = try await wall("Another", owner: owner, app: app)
            let firstID = try first.requireID(), secondID = try second.requireID()
            let wallID = try wallpaper.requireID(), anotherID = try another.requireID()
            // Compare persisted dates: PostgreSQL stores Fluent's creation timestamp at microsecond precision.
            let originalTimestamp = try #require(try await Wallpaper.find(wallID, on: app.db)?.lastUpdateDate)
            let path = "v1/collections/\(firstID)/wallpapers/\(wallID)"
            try await request(.PUT, path, token: token, app: app)
            #expect(try await WallpaperCollection.find(firstID, on: app.db)?.isApproved == false)
            #expect(try await WallpaperCollection.find(secondID, on: app.db)?.isApproved == true)
            let linkedTimestamp = try #require(try await Wallpaper.find(wallID, on: app.db)?.lastUpdateDate)
            #expect(linkedTimestamp == originalTimestamp)
            async let addShared: Void = request(.PUT, "v1/collections/\(secondID)/wallpapers/\(wallID)", token: token, app: app)
            async let addAnother: Void = request(.PUT, "v1/collections/\(secondID)/wallpapers/\(anotherID)", token: token, app: app)
            _ = try await (addShared, addAnother)
            #expect(Set(try await second.$wallpapers.get(reload: true, on: app.db).compactMap(\.id)) == [wallID, anotherID])
            #expect(Set(try await wallpaper.$collections.get(reload: true, on: app.db).compactMap(\.id)) == [firstID, secondID])

            // Retry the same link concurrently after approval: neither request is a new edit.
            let approved = try #require(try await WallpaperCollection.find(firstID, on: app.db))
            approved.isApproved = true
            approved.reviewState = .approved
            try await approved.save(on: app.db)
            let approvedTimestamp = try await WallpaperCollection.find(firstID, on: app.db)?.lastUpdateDate
            let eventCount = try await ModerationEvent.query(on: app.db).count()
            let outboxCount = try await ReplicationOutbox.query(on: app.db).count()
            async let retryOne: Void = request(.PUT, path, token: token, app: app)
            async let retryTwo: Void = request(.PUT, path, token: token, app: app)
            _ = try await (retryOne, retryTwo)
            #expect(try await WallpaperCollection.find(firstID, on: app.db)?.isApproved == true)
            #expect(try await WallpaperCollection.find(firstID, on: app.db)?.lastUpdateDate == approvedTimestamp)
            #expect(try await ModerationEvent.query(on: app.db).count() == eventCount)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == outboxCount)
            #expect(try await WallpaperCollectionWallpaperPivot.query(on: app.db)
                .filter(\.$wallpaperCollection.$id == firstID).count() == 1)

            let otherApproved = try #require(try await WallpaperCollection.find(secondID, on: app.db))
            otherApproved.isApproved = true
            otherApproved.reviewState = .approved
            try await otherApproved.save(on: app.db)
            try await request(.DELETE, path, token: token, app: app)
            #expect(try await WallpaperCollection.find(secondID, on: app.db)?.isApproved == true)
            #expect(try await first.$wallpapers.get(reload: true, on: app.db).isEmpty)
            #expect(Set(try await second.$wallpapers.get(reload: true, on: app.db).compactMap(\.id)) == [wallID, anotherID])
            #expect(try await Wallpaper.find(wallID, on: app.db)?.imageURL == wallpaper.imageURL)
            let unlinked = try #require(try await WallpaperCollection.find(firstID, on: app.db))
            unlinked.isApproved = true
            unlinked.reviewState = .approved
            try await unlinked.save(on: app.db)
            let eventsAfterUnlink = try await ModerationEvent.query(on: app.db).count()
            try await request(.DELETE, path, token: token, app: app)
            try await request(.DELETE, "v1/collections/\(firstID)/wallpapers/\(UUID())", token: token, app: app)
            #expect(try await WallpaperCollection.find(firstID, on: app.db)?.isApproved == true)
            #expect(try await ModerationEvent.query(on: app.db).count() == eventsAfterUnlink)
            let history = try await ModerationEvent.query(on: app.db).filter(\.$collectionID == firstID).all()
            #expect(history.contains { $0.action == .wallpaperLinked && $0.reason == wallID.uuidString })
            #expect(history.contains { $0.action == .wallpaperUnlinked && $0.reason == wallID.uuidString })
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$operation == .delete).count() == 0)
        }
    }

    @Test("Membership requires owners and target consent; unlinking does not require ownership of shared work")
    func authorizationAndConsent() async throws {
        try await withApp { app in
            let (owner, token) = try await user("owner", app: app)
            let (artist, artistToken) = try await user("artist", app: app)
            let (moderator, moderatorToken) = try await user("moderator", app: app)
            moderator.accessRole = .moderator
            try await moderator.save(on: app.db)
            let target = try await collection("Target", owner: owner, app: app)
            let wallpaper = try await wall("Collaborative", owner: owner, app: app)
            try await wallpaper.$artists.attach(artist, on: app.db)
            let targetID = try target.requireID(), wallID = try wallpaper.requireID()
            let path = "v1/collections/\(targetID)/wallpapers/\(wallID)"
            for deniedToken in [artistToken, moderatorToken] {
                try await request(.PUT, path, token: deniedToken, status: .forbidden, app: app)
                try await request(.DELETE, path, token: deniedToken, status: .forbidden, app: app)
            }
            try await request(.PUT, path, token: token, status: .forbidden, app: app)
            #expect(try await target.$wallpapers.get(reload: true, on: app.db).isEmpty)
            #expect(try await WallpaperCollection.find(targetID, on: app.db)?.isApproved == true)
            #expect(try await ModerationEvent.query(on: app.db).count() == 0)
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try artist.requireID(),
                                           collectionID: targetID, permissions: [.credit, .edit])
            try await grant.create(on: app.db)
            try await request(.PUT, path, token: token, status: .forbidden, app: app)
            grant.acceptedAt = .now
            try await grant.save(on: app.db)
            try await request(.PUT, path, token: token, app: app)
            try await request(.PUT, path, token: artistToken, status: .forbidden, app: app)
            try await request(.DELETE, path, token: artistToken, status: .forbidden, app: app)
            // Revoked consent blocks new links, but retrying a current link is harmless.
            grant.revokedAt = .now
            try await grant.save(on: app.db)
            try await request(.PUT, path, token: token, app: app)
            try await request(.DELETE, path, token: token, app: app)
            try await request(.PUT, path, token: token, status: .forbidden, app: app)

            let foreign = try await wall("Foreign", owner: artist, app: app)
            try await request(.PUT, "v1/collections/\(targetID)/wallpapers/\(foreign.requireID())",
                              token: token, status: .forbidden, app: app)
            // Historical/shared membership can be removed by its collection owner alone.
            try await target.$wallpapers.attach(foreign, on: app.db)
            try await request(.DELETE, "v1/collections/\(targetID)/wallpapers/\(foreign.requireID())", token: token, app: app)
            #expect(try await Wallpaper.find(foreign.id, on: app.db) != nil)
            #expect(try await target.$wallpapers.get(reload: true, on: app.db).isEmpty)
        }
    }

    @Test("Nested URL creation attaches atomically and enforces target consent")
    func nestedCreation() async throws {
        try await withApp { app in
            let (owner, token) = try await user("owner", app: app)
            let (artist, _) = try await user("artist", app: app)
            let target = try await collection("Target", owner: owner, app: app)
            let targetID = try target.requireID()
            let asset = UploadAsset(ownerID: try owner.requireID())
            asset.state = .ready
            try await asset.create(on: app.db)
            let imageURL = URL(string: "https://imagedelivery.net/account/\(asset.providerID)/public")!
            let thumbnailURL = URL(string: "https://imagedelivery.net/account/\(asset.providerID)/thumbnail")!
            let payload = WallpaperCreateWithURLDTOV1(name: "Created", imageURL: imageURL,
                                                    proxyImageURL: thumbnailURL, artistIDs: [try owner.requireID()])
            let beforeWalls = try await Wallpaper.query(on: app.db).count()
            try await app.testing().test(.POST, "v1/collections/\(targetID)/wallpapers/url", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(payload)
            }, afterResponse: { response in
                #expect(response.status == .ok)
                let dto = try response.content.decode(WallpaperDTOV1.self)
                #expect(dto.collections?.compactMap(\.id) == [targetID])
            })
            #expect(try await Wallpaper.query(on: app.db).count() == beforeWalls + 1)
            let collaborated = WallpaperCreateWithURLDTOV1(name: "Needs consent", imageURL: imageURL,
                                                         proxyImageURL: thumbnailURL,
                                                         artistIDs: [try owner.requireID(), try artist.requireID()])
            try await app.testing().test(.POST, "v1/collections/\(targetID)/wallpapers/url", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(collaborated)
            }, afterResponse: { #expect($0.status == .forbidden) })
            #expect(try await Wallpaper.query(on: app.db).count() == beforeWalls + 1)
            #expect(try await target.$wallpapers.get(reload: true, on: app.db).count == 1)
        }
    }

    @Test("Wallpaper writes reject collectionIDs and leave membership changes to collection routes")
    func requestBoundaries() async throws {
        try await withApp { app in
            let (owner, token) = try await user("owner", app: app)
            let target = try await collection("Target", owner: owner, app: app)
            let wallpaper = try await wall("Original", owner: owner, app: app)
            let wallID = try wallpaper.requireID(), collectionID = try target.requireID()
            try await target.appendWallpaper(wallpaper, on: app.db)
            for value in ["null", "[]", "[\"\(collectionID)\"]"] {
                for (method, path): (HTTPMethod, String) in [
                    (.POST, "v1/wallpapers/url"), (.PUT, "v1/wallpapers/url/\(wallID)")
                ] {
                    try await app.testing().test(method, path, beforeRequest: {
                        $0.headers.bearerAuthorization = .init(token: token)
                        $0.headers.contentType = .json
                        $0.body = ByteBuffer(string: """
                        {"name":"Must not save","imageURL":"https://example.com/new.png",
                         "proxyImageURL":"https://example.com/thumb.png","artistIDs":["\(try owner.requireID())"],
                         "collectionIDs":\(value)}
                        """)
                    }, afterResponse: { #expect($0.status == .badRequest) })
                }
            }
            for (method, path): (HTTPMethod, String) in [
                (.POST, "v1/wallpapers"), (.PUT, "v1/wallpapers/\(wallID)")
            ] {
                try await app.testing().test(method, "\(path)?collectionIDs=\(collectionID)", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                }, afterResponse: { #expect($0.status == .badRequest) })
            }
            #expect(try await Wallpaper.query(on: app.db).count() == 1)
            #expect(try await Wallpaper.find(wallID, on: app.db)?.name == "Original")
            #expect(try await target.$wallpapers.get(reload: true, on: app.db).map(\.id) == [wallID])
            #expect(try await WallpaperCollection.find(collectionID, on: app.db)?.isApproved == true)
            #expect(try await ModerationEvent.query(on: app.db).count() == 0)
        }
    }

    private func request(_ method: HTTPMethod, _ path: String, token: String,
                         status: HTTPStatus = .noContent, app: Application) async throws {
        try await app.testing().test(method, path, beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
        }, afterResponse: { #expect($0.status == status) })
    }

    private func user(_ name: String, app: Application) async throws -> (User, String) {
        let user = User(clerkID: "membership_\(name)", name: name,
                        imageURL: URL(string: "https://example.com/avatar.png")!, color: "blue", isTeamMember: true)
        try await user.create(on: app.db)
        let token = "sk_membership_\(name)"
        let key = try User.AccessKey(name: "Test", key: token)
        key.$user.id = try user.requireID()
        try await key.create(on: app.db)
        return (user, token)
    }

    private func collection(_ name: String, owner: User, app: Application) async throws -> WallpaperCollection {
        let collection = WallpaperCollection(lastUpdateDate: .now, name: name, isExclusive: false,
                                             aiUse: "none", tags: [], isApproved: true)
        collection.ownerID = try owner.requireID()
        collection.reviewState = .approved
        try await collection.create(on: app.db)
        return collection
    }

    private func wall(_ name: String, owner: User, app: Application) async throws -> Wallpaper {
        let wallpaper = Wallpaper(lastUpdateDate: Date(timeIntervalSince1970: 1_700_000_000), name: name,
                                  imageURL: URL(string: "https://example.com/art.png")!,
                                  proxyImageURL: URL(string: "https://example.com/thumb.png")!,
                                  aiUse: "none", tags: [], keywords: [])
        wallpaper.ownerID = try owner.requireID()
        try await wallpaper.create(on: app.db)
        try await wallpaper.$artists.attach(owner, on: app.db)
        return wallpaper
    }

    private func withApp(_ body: (Application) async throws -> Void) async throws {
        let previousReplication = Environment.get("FIREBASE_REPLICATION_ENABLED")
        setenv("FIREBASE_REPLICATION_ENABLED", "true", 1)
        defer {
            if let previousReplication { setenv("FIREBASE_REPLICATION_ENABLED", previousReplication, 1) }
            else { unsetenv("FIREBASE_REPLICATION_ENABLED") }
        }
        try await withBackendApp { app in
            try await body(app)
        }
    }
}
