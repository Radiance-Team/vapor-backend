@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Wallpapers within collections", .serialized)
struct V1CollectionWallpaperOrderingTests {
    private let fixture = ImportedUserFixture()

    @Test("Collection array order persists independently, survives wallpaper edits, and replicates")
    func orderingLifecycle() async throws {
        try await fixture.withApp { app in
            let owner = try await fixture.imported(app, clerkID: "ordering_owner")
            owner.isVerifiedArtist = true
            try await owner.save(on: app.db)
            let token = try await fixture.key(for: owner, on: app)
            let walls = try await makeWallpapers(owner: owner, on: app)
            let ids = try walls.map { try $0.requireID() }
            let first = UUID(), second = UUID()
            let original = [ids[2], ids[0], ids[1]]
            let other = [ids[1], ids[2], ids[0]]
            try await writeCollection(.POST, id: first, ids: original, token: token, expectedIDs: original, on: app)
            try await writeCollection(.POST, id: second, ids: other, token: token, expectedIDs: other, on: app)
            for path in ["v1/collections/\(first)", "v1/collections/\(first)/manage"] {
                try await app.testing().test(.GET, path, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(WallpaperCollectionDTOV1.self).wallpapers?.compactMap(\.id) == original)
                })
            }
            try await app.testing().test(.GET, "v1/collections") { response async throws in
                let page = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                #expect(page.items.first { $0.id == first }?.wallpapers?.compactMap(\.id) == original)
            }
            let reordered = [ids[0], ids[1], ids[2]]
            try await writeCollection(.PUT, id: first, ids: reordered, token: token, expectedIDs: reordered, on: app)
            let collection = try #require(try await WallpaperCollection.find(first, on: app.db))
            let memberships = try await collection.orderedWallpaperMemberships(on: app.db)
            #expect(memberships.map(\.order) == [0, 1, 2])
            #expect(memberships.map { $0.$wallpaper.id } == reordered)
            let secondCollection = try #require(try await WallpaperCollection.find(second, on: app.db))
            #expect(try await secondCollection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == other)
            // Reordering withdraws publication, and only approved collections are mirrored.
            #expect(!collection.isApproved)
            #expect(try await FirebaseReplication.projection(kind: .collection, id: first, on: app.db).documents.isEmpty)
            let (_, moderatorToken) = try await fixture.admin(app)
            try await app.testing().test(.POST, "v1/collections/\(first)/approve", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: moderatorToken)
            }, afterResponse: { response in #expect(response.status == .ok) })
            for (id, expected) in [(first, reordered), (second, other)] {
                let projection = try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db)
                let children = projection.documents.filter { $0.name.contains("/Wallpapers/") }
                #expect(children.map { String($0.name.split(separator: "/").last!) } == expected.map(\.uuidString))
                #expect(children.map { $0.fields["order"] } == [0, 1, 2].map(MirrorValue.integer))
            }
            // Wallpaper metadata edits preserve every collection's pivot positions.
            try await editWallpaper(ids[2], token: token, on: app)
            #expect(try await collection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == reordered)
            #expect(try await secondCollection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == other)
            // Remove from the first collection, then add it back at the end without moving the second.
            try await membership(.DELETE, collectionID: first, wallpaperID: ids[2], token: token, on: app)
            let shorter = [ids[1], ids[0]]
            try await writeCollection(.PUT, id: first, ids: shorter, token: token, expectedIDs: shorter, on: app)
            try await membership(.PUT, collectionID: first, wallpaperID: ids[2], token: token, on: app)
            // Retrying an existing link does not move it in either collection.
            try await membership(.PUT, collectionID: first, wallpaperID: ids[0], token: token, on: app)
            #expect(try await collection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == shorter + [ids[2]])
            #expect(try await secondCollection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == other)
            #expect(try await Wallpaper.query(on: app.db).count() == 3)
            try await app.testing().test(.POST, "v1/collections/\(first)/wallpapers/url", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(WallpaperCreateWithURLDTOV1(name: "Appended", imageURL: URL(string: "https://example.com/new.png")!,
                    proxyImageURL: URL(string: "https://example.com/new-thumb.png")!, artistIDs: [owner.requireID()]))
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let createdID = try #require(try response.content.decode(WallpaperDTOV1.self).id)
                #expect(try await collection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == shorter + [ids[2], createdID])
                #expect(try await secondCollection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == other)
            })
        }
    }

    @Test("Metadata preserves order; invalid membership lists and unauthorized reorders roll back")
    func validationAndCompatibility() async throws {
        try await fixture.withApp { app in
            let owner = try await fixture.imported(app, clerkID: "ordering_owner")
            let token = try await fixture.key(for: owner, on: app)
            let walls = try await makeWallpapers(owner: owner, on: app)
            let ids = try walls.reversed().map { try $0.requireID() }
            let id = UUID()
            try await writeCollection(.POST, id: id, ids: ids, token: token, expectedIDs: ids, on: app)
            for array in [nil, "null"] as [String?] {
                try await writeCollection(.PUT, id: id, array: array, token: token, expectedIDs: ids, on: app)
            }
            try await writeCollection(.PUT, id: id, array: "[]", token: token,
                                      expectedIDs: ids, status: .badRequest, on: app)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            let before = try await collection.orderedWallpaperMemberships(on: app.db).map(\.id)
            try await writeCollection(.PUT, id: id, ids: [ids[0], ids[0]], token: token,
                                      expectedIDs: ids, status: .badRequest, on: app)
            #expect(try await collection.orderedWallpaperMemberships(on: app.db).map(\.id) == before)
            // Reject stale or incomplete lists because reordering must not add or remove members.
            for invalid in [[], [ids[0]], ids + [UUID()]] {
                try await writeCollection(.PUT, id: id, ids: invalid, token: token,
                                          expectedIDs: ids, status: .conflict, on: app)
            }
            // Applying the same display order is a no-op even after publication.
            collection.isApproved = true
            collection.reviewState = .approved
            try await collection.save(on: app.db)
            let timestamp = try await WallpaperCollection.find(id, on: app.db)?.lastUpdateDate
            let historyCount = try await ModerationEvent.query(on: app.db).count()
            let outboxCount = try await ReplicationOutbox.query(on: app.db).count()
            try await writeCollection(.PUT, id: id, ids: ids, token: token, expectedIDs: ids, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == true)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.lastUpdateDate == timestamp)
            #expect(try await ModerationEvent.query(on: app.db).count() == historyCount)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == outboxCount)
            try await writeCollection(.PUT, id: UUID(), ids: ids, token: token,
                                      expectedIDs: ids, status: .notFound, on: app)
            try await app.testing().test(.PUT, "v1/collections/\(id)/wallpapers/order") { response in
                #expect(response.status == .unauthorized)
            }
            let duplicateID = UUID()
            try await writeCollection(.POST, id: duplicateID, ids: [ids[0], ids[0]], token: token,
                                      expectedIDs: [], status: .badRequest, on: app)
            #expect(try await WallpaperCollection.find(duplicateID, on: app.db) == nil)
            let editor = try await fixture.imported(app, clerkID: "ordering_editor")
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try editor.requireID(),
                                           collectionID: id, permissions: [.edit])
            grant.acceptedAt = .now
            try await grant.create(on: app.db)
            let editorToken = try await fixture.key(for: editor, on: app)
            try await writeCollection(.PUT, id: id, ids: Array(ids.reversed()), token: editorToken,
                                      expectedIDs: ids, status: .forbidden, on: app)
            editor.accessRole = .moderator
            try await editor.save(on: app.db)
            try await writeCollection(.PUT, id: id, ids: Array(ids.reversed()), token: editorToken,
                                      expectedIDs: ids, status: .forbidden, on: app)
            #expect(try await collection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == ids)
            #expect(try await collection.orderedWallpaperMemberships(on: app.db).map(\.id) == before)
            try await app.testing().test(.GET, "v1/collections/mine", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(try response.content.decode([WallpaperCollectionDTOV1].self).first?.wallpapers?.compactMap(\.id) == ids)
            })
        }
    }

    @Test("Adding and reverting order retains legacy memberships with deterministic tie ordering")
    func legacyMigration() async throws {
        try await fixture.withApp { app in
            let owner = try await fixture.imported(app, clerkID: "ordering_owner")
            let walls = try await makeWallpapers(owner: owner, on: app)
            let collection = WallpaperCollection(name: "Legacy", isExclusive: false, aiUse: "none", tags: [])
            try await collection.create(on: app.db)
            let migration = WallpaperCollectionWallpaperPivot.AddOrder()
            try await migration.revert(on: app.db)
            for wall in walls.reversed() {
                let pivot = LegacyMembership()
                pivot.$wallpaper.id = try wall.requireID()
                pivot.$collection.id = try collection.requireID()
                try await pivot.create(on: app.db)
            }
            try await migration.prepare(on: app.db)
            let memberships = try await collection.orderedWallpaperMemberships(on: app.db)
            #expect(memberships.map(\.order) == [0, 0, 0])
            #expect(memberships.map { $0.$wallpaper.id } == walls.map { $0.id! })
            try await migration.revert(on: app.db)
            #expect(try await LegacyMembership.query(on: app.db).count() == 3)
            try await migration.prepare(on: app.db)
        }
    }

    private func makeWallpapers(owner: User, on app: Application) async throws -> [Wallpaper] {
        var walls: [Wallpaper] = []
        for index in 1...3 {
            let wall = Wallpaper(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(index)")!,
                                 name: "Wallpaper \(index)", imageURL: URL(string: "https://example.com/a.png")!,
                                 proxyImageURL: URL(string: "https://example.com/b.png")!, aiUse: "none", tags: [], keywords: [])
            wall.ownerID = try owner.requireID()
            try await wall.create(on: app.db)
            try await wall.$artists.attach(owner, on: app.db)
            walls.append(wall)
        }
        return walls
    }

    private func writeCollection(_ method: HTTPMethod, id: UUID, ids: [UUID], token: String,
                                 expectedIDs: [UUID], status: HTTPStatus = .ok, on app: Application) async throws {
        if method == .POST {
            let array = "[" + ids.map { "{\"id\":\"\($0)\"}" }.joined(separator: ",") + "]"
            try await writeCollection(method, id: id, array: array, token: token, expectedIDs: expectedIDs, status: status, on: app)
        } else {
            try await app.testing().test(.PUT, "v1/collections/\(id)/wallpapers/order", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(WallpaperOrderDTOV1(wallpaperIDs: ids))
            }, afterResponse: { response async throws in
                #expect(response.status == (status == .ok ? .noContent : status))
                if status == .ok {
                    let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
                    #expect(try await collection.toDTO(for: app.db).wallpapers?.compactMap(\.id) == expectedIDs)
                }
            })
        }
    }

    private func writeCollection(_ method: HTTPMethod, id: UUID, array: String?, token: String,
                                 expectedIDs: [UUID], status: HTTPStatus = .ok, on app: Application) async throws {
        let path = method == .POST ? "v1/collections" : "v1/collections/\(id)"
        let extra = array.map { ",\"wallpapers\":\($0)" } ?? ""
        try await app.testing().test(method, path, beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            $0.headers.contentType = .json
            $0.body = ByteBuffer(string: "{\"id\":\"\(id)\",\"name\":\"Ordered\",\"isExclusive\":false,\"artists\":[]\(extra)}")
        }, afterResponse: { response async throws in
            #expect(response.status == status)
            if status == .ok {
                #expect(try response.content.decode(WallpaperCollectionDTOV1.self).wallpapers?.compactMap(\.id) == expectedIDs)
            }
        })
    }

    private func editWallpaper(_ id: UUID, token: String, on app: Application) async throws {
        try await app.testing().test(.PUT, "v1/wallpapers/url/\(id)", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            try $0.content.encode(WallpaperUpdateWithURLDTOV1(name: "Edited"))
        }, afterResponse: { response async throws in #expect(response.status == .ok) })
    }

    private func membership(_ method: HTTPMethod, collectionID: UUID, wallpaperID: UUID,
                            token: String, on app: Application) async throws {
        try await app.testing().test(method, "v1/collections/\(collectionID)/wallpapers/\(wallpaperID)", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
        }, afterResponse: { response in #expect(response.status == .noContent) })
    }

    private final class LegacyMembership: Model, @unchecked Sendable {
        static let schema = WallpaperCollectionWallpaperPivot.schema
        @ID var id: UUID?
        @Parent(key: "wallpaper_id") var wallpaper: Wallpaper
        @Parent(key: "collection_id") var collection: WallpaperCollection
        init() {}
    }
}
