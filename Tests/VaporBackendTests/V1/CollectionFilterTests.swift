@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Collection filters", .serialized)
struct V1CollectionFilterTests {

    private func collection(_ app: Application, tags: [String], approved: Bool = true,
                            year: Int? = nil) async throws -> WallpaperCollection {
        let collection = WallpaperCollection(name: "Collection", isExclusive: false, aiUse: "none",
                                            tags: tags, isApproved: approved)
        if let year { collection.adventOfWallpaperDetails = .init(year: year, day: 2) }
        try await collection.create(on: app.db)
        return collection
    }

    private func wallpaper(_ app: Application, collection: WallpaperCollection, artist: User) async throws {
        let wallpaper = Wallpaper(name: "Wallpaper", imageURL: URL(string: "https://example.com/original")!,
                                  proxyImageURL: URL(string: "https://example.com/proxy")!, aiUse: "none", tags: [], keywords: [])
        try await wallpaper.create(on: app.db)
        try await wallpaper.$artists.attach(artist, on: app.db)
        try await collection.appendWallpaper(wallpaper, on: app.db)
    }

    @Test("Invalid filters fail before database access")
    func invalidFilters() async throws {
        let app = try await makeTestApplication()
        do {
            try app.grouped("v1").register(collection: WallpaperCollectionsController())
            for query in ["tag=", "artistName=%20", "adventYear=0", "adventYear=abc"] {
                try await app.testing().test(.GET, "v1/collections?\(query)") {
                    #expect($0.status == .badRequest)
                }
            }
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Tag filters match whole values in both storage forms before pagination")
    func filteredPagination() async throws {
        try await withBackendApp { app in
            let first = try await collection(app, tags: ["blue"])
            first.tagsString = "  BLUE , gold"
            try await first.save(on: app.db)
            let legacy = try await collection(app, tags: ["blue"])
            legacy.tagsString = nil
            try await legacy.save(on: app.db)
            let overridden = try await collection(app, tags: ["blue"])
            overridden.tagsString = "gold"
            try await overridden.save(on: app.db)
            _ = try await collection(app, tags: ["bluebird"])
            _ = try await collection(app, tags: ["blue"], approved: false)
            var seen: Set<UUID> = []
            for page in 1...2 {
                try await app.testing().test(.GET, "v1/collections?tag=%20Blue%20&per=1&page=\(page)") { response in
                    #expect(response.status == .ok)
                    let result = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                    #expect(result.metadata.total == 2)
                    #expect(result.items.count == 1)
                    seen.insert(try #require(result.items.first?.id))
                }
            }
            #expect(seen == Set([try first.requireID(), try legacy.requireID()]))
        }
    }

    @Test("Artist and Advent filters combine with tags and count each collection once")
    func combinedFilters() async throws {
        try await withBackendApp { app in
            let artist = try await ImportedUserFixture().imported(app)
            let matching = try await collection(app, tags: ["blue"], year: 2025)
            try await wallpaper(app, collection: matching, artist: artist)
            try await wallpaper(app, collection: matching, artist: artist)
            let otherYear = try await collection(app, tags: ["blue"], year: 2024)
            try await wallpaper(app, collection: otherYear, artist: artist)
            let unpublished = try await collection(app, tags: ["blue"], approved: false, year: 2025)
            try await wallpaper(app, collection: unpublished, artist: artist)
            _ = try await collection(app, tags: ["blue"], year: 2025)
            try await app.testing().test(.GET, "v1/collections?tag=blue&artistName=%20imported%20artist%20&adventYear=2025&per=1") { response in
                #expect(response.status == .ok)
                let result = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                #expect(result.metadata.total == 1)
                #expect(result.items.map(\.id) == [matching.id])
            }
            try await app.testing().test(.GET, "v1/collections?artistName=unknown&per=1") { response in
                let result = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                #expect(result.items.isEmpty)
                #expect(result.metadata.total == 0)
            }
        }
    }
}
