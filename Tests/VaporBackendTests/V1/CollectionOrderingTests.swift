@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Collection ordering", .serialized)
struct V1CollectionOrderingTests {
    @Test("Unknown collection sort values return 400 without querying the database")
    func invalidSort() async throws {
        let app = try await makeTestApplication()
        do {
            try app.grouped("v1").register(collection: WallpaperCollectionsController())
            try await app.testing().test(.GET, "v1/collections?sort=unknown") { response in
                #expect(response.status == .badRequest)
            }
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Creation ordering is the default and update ordering remains available")
    func paginatedCreationOrder() async throws {
        try await withBackendApp { app in
            let ids = [UUID(), UUID(), UUID()]
            for (index, id) in ids.enumerated() {
                let collection = WallpaperCollection(id: id, name: "Collection \(index)",
                                                     isExclusive: false, aiUse: "none", tags: [], isApproved: true)
                try await collection.create(on: app.db)
                // Oldest creation is deliberately most recently updated.
                let created = Date(timeIntervalSince1970: Double(index + 1) * 1000)
                let updated = Date(timeIntervalSince1970: Double(3 - index) * 1000)
                try await WallpaperCollection.query(on: app.db).filter(\.$id == id)
                    .set(\.$createdAt, to: created)
                    .set(\.$lastUpdateDate, to: updated).update()
            }
            for (page, id) in [ids[2], ids[1], ids[0]].enumerated() {
                try await app.testing().test(.GET, "v1/collections?sort=createdAt&per=1&page=\(page + 1)") { response in
                    #expect(response.status == .ok)
                    let result = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                    #expect(result.items.map(\.id) == [id])
                    #expect(result.metadata.total == 3)
                }
            }
            try await app.testing().test(.GET, "v1/collections?per=1") { response in
                let result = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                #expect(result.items.first?.id == ids[2])
            }
            try await app.testing().test(.GET, "v1/collections?sort=lastUpdateDate&per=1") { response in
                let result = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                #expect(result.items.first?.id == ids[0])
            }
        }
    }
}
