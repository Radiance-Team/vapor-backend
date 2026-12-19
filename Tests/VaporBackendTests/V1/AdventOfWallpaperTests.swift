@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Collection Advent metadata", .serialized)
struct V1AdventOfWallpaperTests {

    @Test("Existing collections upgrade with no Advent date and rollback retains their data")
    func migrationLifecycle() async throws {
        try await withBackendApp { app in
            let collection = WallpaperCollection(name: "Legacy", isExclusive: false, aiUse: "none", tags: [])
            try await collection.create(on: app.db)
            let migration = WallpaperCollection.AddAdventOfWallpaperDetails()
            try await migration.revert(on: app.db)
            #expect(try await LegacyCollection.find(collection.id, on: app.db)?.name == "Legacy")
            try await migration.prepare(on: app.db)
            let upgraded = try #require(try await WallpaperCollection.find(collection.id, on: app.db))
            #expect(upgraded.adventOfWallpaperDetails.toDTO() == nil)
            upgraded.adventOfWallpaperDetails = .init(year: 2025, day: 25)
            try await upgraded.save(on: app.db)
            let persisted = try #require(try await WallpaperCollection.query(on: app.db)
                .filter(\.$adventOfWallpaperDetails.$year == 2025)
                .filter(\.$adventOfWallpaperDetails.$day == 25).first())
            #expect(persisted.id == collection.id)
            #expect(persisted.adventOfWallpaperDetails.toDTO() == .init(year: 2025, day: 25))
            try await migration.revert(on: app.db)
            #expect(try await LegacyCollection.find(collection.id, on: app.db)?.name == "Legacy")
            // Restore the registered migration before autoRevert unwinds the full schema.
            try await migration.prepare(on: app.db)
        }
    }

    @Test("Collection API and Firebase expose one Advent date per collection, never per wallpaper")
    func apiLifecycle() async throws {
        try await withBackendApp { app in
            let owner = User(clerkID: "advent_owner", name: "Owner",
                             imageURL: URL(string: "https://example.com/owner.png")!, color: "blue",
                             isTeamMember: true, isVerifiedArtist: true)
            try await owner.create(on: app.db)
            let token = try await ImportedUserFixture().key(for: owner, on: app)
            let wall = Wallpaper(name: "Wallpaper", imageURL: URL(string: "https://example.com/w.png")!,
                                 proxyImageURL: URL(string: "https://example.com/p.png")!, aiUse: "none", tags: [], keywords: [])
            wall.ownerID = try owner.requireID()
            try await wall.create(on: app.db)
            try await wall.$artists.attach(owner, on: app.db)
            let wallID = try wall.requireID()
            let firstID = UUID(), secondID = UUID()
            let original = AdventOfWallpaperDetailsDTOV1(year: 2026, day: 1)
            let other = AdventOfWallpaperDetailsDTOV1(year: 2027, day: 2)

            func write(_ method: HTTPMethod, id: UUID, details: String?, expected: AdventOfWallpaperDetailsDTOV1?,
                       authorization: String = token, status: HTTPStatus = .ok) async throws {
                let extra = details.map { ",\"adventOfWallpaperDetails\":\($0)" } ?? ""
                let membership = method == .POST ? ",\"wallpapers\":[{\"id\":\"\(wallID)\"}]" : ""
                try await app.testing().test(method, method == .POST ? "v1/collections" : "v1/collections/\(id)", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: authorization)
                    $0.headers.contentType = .json
                    $0.body = ByteBuffer(string: """
                    {"id":"\(id)","name":"Advent","isExclusive":false,"artists":[]\(membership)\(extra)}
                    """)
                }, afterResponse: { response async throws in
                    #expect(response.status == status)
                    if status == .ok {
                        let dto = try response.content.decode(WallpaperCollectionDTOV1.self)
                        #expect(dto.adventOfWallpaperDetails == expected)
                        let json = try #require(try JSONSerialization.jsonObject(with: Data(response.body.readableBytesView)) as? [String: Any])
                        if expected == nil { #expect(json["adventOfWallpaperDetails"] is NSNull) }
                        let wallpapers = try #require(json["wallpapers"] as? [[String: Any]])
                        #expect(wallpapers.allSatisfy { !$0.keys.contains("adventOfWallpaperDetails") })
                    }
                })
            }

            try await write(.POST, id: firstID, details: "{\"year\":2026,\"day\":1}", expected: original)
            try await write(.POST, id: secondID, details: "{\"year\":2027,\"day\":2}", expected: other)
            try await write(.POST, id: UUID(), details: nil, expected: nil)
            for path in ["v1/collections/\(firstID)", "v1/collections/\(firstID)/manage"] {
                try await app.testing().test(.GET, path, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(WallpaperCollectionDTOV1.self).adventOfWallpaperDetails == original)
                })
            }
            try await app.testing().test(.GET, "v1/collections") { response in
                let page = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                #expect(page.items.first { $0.id == firstID }?.adventOfWallpaperDetails == original)
            }
            try await app.testing().test(.GET, "v1/wallpapers/\(wallID)") { response in
                let dto = try response.content.decode(WallpaperDTOV1.self)
                #expect(dto.collections?.first { $0.id == firstID }?.adventOfWallpaperDetails == original)
                #expect(dto.collections?.first { $0.id == secondID }?.adventOfWallpaperDetails == other)
                let json = try #require(try JSONSerialization.jsonObject(with: Data(response.body.readableBytesView)) as? [String: Any])
                #expect(!json.keys.contains("adventOfWallpaperDetails"))
            }
            let projection = try await FirebaseReplication.projection(kind: .collection, id: firstID, on: app.db)
            let fields = try #require(projection.documents.first?.fields["advent_of_wallpaper_details"]?.mapValue?.fields)
            #expect(fields["year"] == .integer(2026))
            #expect(fields["day"] == .integer(1))
            #expect(projection.documents.dropFirst().allSatisfy { $0.fields["advent_of_wallpaper_details"] == nil })
            let writes = try FirestoreReplicationTransport.writes(for: projection, prefix: "test")
            #expect(writes.first?.updateMask?.fieldPaths.contains("advent_of_wallpaper_details.year") == true)
            #expect(writes.first?.updateMask?.fieldPaths.contains("advent_of_wallpaper_details.day") == true)

            for details in ["{\"year\":2026}", "{\"year\":\"2026\",\"day\":1}",
                            "{\"year\":0,\"day\":1}", "{\"year\":2026,\"day\":0}"] {
                try await write(.PUT, id: firstID, details: details, expected: original, status: .badRequest)
                let unchanged = try #require(try await WallpaperCollection.find(firstID, on: app.db))
                #expect(unchanged.adventOfWallpaperDetails.toDTO() == original)
                #expect(unchanged.isApproved)
            }
            let invalidID = UUID()
            try await write(.POST, id: invalidID, details: "{\"year\":0,\"day\":1}", expected: nil, status: .badRequest)
            #expect(try await WallpaperCollection.find(invalidID, on: app.db) == nil)
            let outsider = try await ImportedUserFixture().imported(app, clerkID: "advent_outsider")
            let outsiderToken = try await ImportedUserFixture().key(for: outsider, on: app)
            try await write(.PUT, id: firstID, details: "null", expected: original,
                            authorization: outsiderToken, status: .forbidden)
            #expect(try await WallpaperCollection.find(firstID, on: app.db)?.adventOfWallpaperDetails.toDTO() == original)

            try await write(.PUT, id: firstID, details: nil, expected: original)
            let updated = AdventOfWallpaperDetailsDTOV1(year: 2026, day: 3)
            try await write(.PUT, id: firstID, details: "{\"year\":2026,\"day\":3}", expected: updated)
            try await write(.PUT, id: firstID, details: "null", expected: nil)
            #expect(try await WallpaperCollection.find(secondID, on: app.db)?.adventOfWallpaperDetails.toDTO() == other)
            let cleared = try #require(try await WallpaperCollection.find(firstID, on: app.db))
            #expect(cleared.adventOfWallpaperDetails.year == nil)
            #expect(cleared.adventOfWallpaperDetails.day == nil)
            cleared.isApproved = true
            try await cleared.save(on: app.db)
            let clearedProjection = try await FirebaseReplication.projection(kind: .collection, id: firstID, on: app.db)
            #expect(clearedProjection.documents.first?.fields["advent_of_wallpaper_details"] == .null)
            let clearedWrites = try FirestoreReplicationTransport.writes(for: clearedProjection, prefix: "test")
            #expect(clearedWrites.first?.updateMask?.fieldPaths.contains("advent_of_wallpaper_details") == true)
        }
    }

    private final class LegacyCollection: Model, @unchecked Sendable {
        static let schema = WallpaperCollection.schema
        @ID var id: UUID?
        @Field(key: "name") var name: String
        init() {}
    }
}
