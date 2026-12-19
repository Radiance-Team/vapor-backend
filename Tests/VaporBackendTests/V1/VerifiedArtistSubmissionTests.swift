@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Verified artist submissions", .serialized)
struct V1VerifiedArtistSubmissionTests {
    private let fixture = ImportedUserFixture()

    @Test("Only backend verification enables immediate publication", arguments: [false, true])
    func creation(verified: Bool) async throws {
        try await fixture.withApp { app in
            let (owner, token) = try await artist(verified: verified, on: app)
            let wall = try await wallpaper(owner: owner, on: app)
            let id = UUID()
            try await create(id: id, wall: wall, token: token, on: app)
            try await assertPublication(id: id, approved: verified, on: app)
            try await app.testing().test(.GET, "v1/wallpapers/\(wall.requireID())") { response in
                #expect(response.status == (verified ? .ok : .notFound))
            }
            let events = try await ModerationEvent.query(on: app.db).filter(\.$collectionID == id).all()
            #expect(Set(events.map(\.action.rawValue)) == (verified ? ["submitted", "approved"] : ["submitted"]))
            #expect(events.allSatisfy { $0.actorID == owner.id })
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$entityID == id).count() == (verified ? 1 : 0))
            // Verification does not grant access to moderator endpoints.
            try await app.testing().test(.POST, "v1/collections/\(id)/approve", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response in #expect(response.status == .forbidden) })
        }
    }

    @Test("Empty verified submissions remain drafts for collaboration setup")
    func emptySubmission() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await artist(verified: true, on: app)
            let id = UUID()
            try await create(id: id, wall: nil, token: token, on: app)
            try await assertPublication(id: id, approved: false, reviewState: .draft, on: app)
            #expect(try await ModerationEvent.query(on: app.db).filter(\.$collectionID == id).count() == 0)
        }
    }

    @Test("Draft and rejected resubmissions use current submitter verification", arguments: [false, true])
    func resubmission(verified: Bool) async throws {
        try await fixture.withApp { app in
            let (owner, token) = try await artist(verified: !verified, on: app)
            let wall = try await wallpaper(owner: owner, on: app)
            let id = UUID()
            try await create(id: id, wall: wall, token: token, on: app)
            owner.isVerifiedArtist = verified
            try await owner.save(on: app.db)
            for state in [CollectionReviewState.draft, .rejected] {
                let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
                collection.isApproved = false
                collection.reviewState = state
                try await collection.save(on: app.db)
                try await resubmit(id: id, token: token, on: app)
                try await assertPublication(id: id, approved: verified, on: app)
                try await resubmit(id: id, token: token, expected: .conflict, on: app)
            }
            #expect(try await ModerationEvent.query(on: app.db).filter(\.$action == .submitted).count() == 2)
            #expect(try await ModerationEvent.query(on: app.db).filter(\.$action == .resubmitted).count() == 1)
        }
    }

    @Test("Verification bypass follows an authorized submitter, not the owner", arguments: [false, true])
    func collaborator(verified: Bool) async throws {
        try await fixture.withApp { app in
            let (owner, ownerToken) = try await artist(verified: !verified, on: app)
            let (submitter, token) = try await artist(verified: verified, on: app)
            let wall = try await wallpaper(owner: owner, on: app)
            let id = UUID()
            try await create(id: id, wall: wall, token: ownerToken, on: app)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            collection.isApproved = false
            collection.reviewState = .draft
            try await collection.save(on: app.db)
            try await resubmit(id: id, token: token, expected: .forbidden, on: app)
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try submitter.requireID(),
                                           collectionID: id, permissions: [.edit])
            grant.acceptedAt = .now
            try await grant.create(on: app.db)
            try await resubmit(id: id, token: token, expected: .forbidden, on: app)
            grant.permissions = [.submit]
            try await grant.save(on: app.db)
            try await resubmit(id: id, token: token, on: app)
            try await assertPublication(id: id, approved: verified, on: app)
            let approvals = try await ModerationEvent.query(on: app.db)
                .filter(\.$collectionID == id).filter(\.$action == .approved)
                .filter(\.$actorID == submitter.requireID()).count()
            #expect(approvals == (verified ? 1 : 0))
        }
    }

    @Test("Revoked credit consent blocks automatic approval and rolls back submission")
    func revokedCredit() async throws {
        try await fixture.withApp { app in
            let (owner, token) = try await artist(verified: true, on: app)
            let (credited, _) = try await artist(verified: false, on: app)
            let wall = try await wallpaper(owner: owner, on: app)
            let id = UUID()
            try await create(id: id, wall: wall, token: token, on: app)
            try await wall.$artists.attach(credited, on: app.db)
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try credited.requireID(),
                                           collectionID: id, permissions: [.credit])
            grant.acceptedAt = .now
            grant.revokedAt = .now
            try await grant.create(on: app.db)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            collection.isApproved = false
            collection.reviewState = .rejected
            try await collection.save(on: app.db)
            let events = try await ModerationEvent.query(on: app.db).count()
            let outbox = try await ReplicationOutbox.query(on: app.db).count()
            try await resubmit(id: id, token: token, expected: .forbidden, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.reviewState == .rejected)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == false)
            #expect(try await ModerationEvent.query(on: app.db).count() == events)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == outbox)
            // Creation must not use verified status to adopt an existing wallpaper with invalid credit.
            let deniedID = UUID()
            try await create(id: deniedID, wall: wall, token: token, expected: .forbidden, on: app)
            #expect(try await WallpaperCollection.find(deniedID, on: app.db) == nil)
        }
    }

    @Test("Impersonation uses the acting artist's verification and audits the administrator", arguments: [false, true])
    func impersonation(verified: Bool) async throws {
        try await fixture.withApp { app in
            let (owner, _) = try await artist(verified: verified, on: app)
            let (admin, token) = try await fixture.admin(app)
            admin.isVerifiedArtist = !verified
            try await admin.save(on: app.db)
            let wall = try await wallpaper(owner: owner, on: app)
            let id = UUID()
            try await create(id: id, wall: wall, token: token,
                             prefix: "v1/admin/by-id/\(owner.requireID())/", on: app)
            try await assertPublication(id: id, approved: verified, on: app)
            let events = try await ModerationEvent.query(on: app.db).filter(\.$collectionID == id).all()
            #expect(events.allSatisfy { $0.actorID == admin.id })
        }
    }

    private func artist(verified: Bool, on app: Application) async throws -> (User, String) {
        let user = try await fixture.imported(app, clerkID: "artist_\(UUID())")
        user.isVerifiedArtist = verified
        try await user.save(on: app.db)
        return (user, try await fixture.key(for: user, on: app))
    }

    private func wallpaper(owner: User, on app: Application) async throws -> Wallpaper {
        let wall = Wallpaper(lastUpdateDate: .now, name: "Submission", imageURL: URL(string: "https://example.com/a.png")!,
                             proxyImageURL: URL(string: "https://example.com/b.png")!, aiUse: "none", tags: [], keywords: [])
        wall.ownerID = try owner.requireID()
        try await wall.create(on: app.db)
        try await wall.$artists.attach(owner, on: app.db)
        return wall
    }

    private func create(id: UUID, wall: Wallpaper?, token: String, expected: HTTPStatus = .ok,
                        prefix: String = "v1/", on app: Application) async throws {
        // Hostile publication fields must never override backend verification.
        let wallpaperJSON = try wall.map { "{\"id\":\"\(try $0.requireID())\"}" } ?? ""
        try await app.testing().test(.POST, "\(prefix)collections", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            $0.headers.contentType = .json
            $0.body = ByteBuffer(string: """
                {"id":"\(id)","name":"Submission","isExclusive":false,"artists":[],
                 "wallpapers":[\(wallpaperJSON)],"isApproved":true,"reviewState":"approved","isVerifiedArtist":true}
                """)
        }, afterResponse: { response in #expect(response.status == expected) })
    }

    private func resubmit(id: UUID, token: String, expected: HTTPStatus = .ok, on app: Application) async throws {
        try await app.testing().test(.POST, "v1/collections/\(id)/submit", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
        }, afterResponse: { response in #expect(response.status == expected) })
    }

    private func assertPublication(id: UUID, approved: Bool, reviewState: CollectionReviewState? = nil,
                                   on app: Application) async throws {
        let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
        #expect(collection.isApproved == approved)
        #expect(collection.reviewState == (reviewState ?? (approved ? .approved : .pending)))
        try await app.testing().test(.GET, "v1/collections/\(id)") { response in
            #expect(response.status == (approved ? .ok : .notFound))
        }
        let (admin, adminToken) = try await artist(verified: false, on: app)
        admin.accessRole = .admin
        try await admin.save(on: app.db)
        try await app.testing().test(.GET, "v1/collections/queue", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: adminToken)
        }, afterResponse: { response in
            #expect(response.status == .ok)
            let queue = try response.content.decode([WallpaperCollectionDTOV1].self)
            #expect(queue.contains { $0.id == id } == (collection.reviewState == .pending))
        })
        let projection = try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db)
        #expect(projection.root == "Collections/\(id)")
        #expect(projection.documents.isEmpty == !approved)
    }
}
