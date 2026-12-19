@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Wallpaper discover", .serialized)
struct V1WallpaperDiscoverTests {
    @Test("Discover is public, distinct, and includes only published collection context")
    func visibilityAndMetadata() async throws {
        try await withBackendApp { app in
            try await app.testing().test(.GET, "v1/wallpapers/discover") { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode([WallpaperDTOV1].self).isEmpty)
            }
            let artist = User(name: "Discover artist", imageURL: URL(string: "https://example.com/artist.png")!,
                              color: "blue", roles: [.artist], isTeamMember: false)
            try await artist.create(on: app.db)
            let first = try await collection("First", approved: true, on: app.db)
            let second = try await collection("Second", approved: true, on: app.db)
            let pending = try await collection("Pending", approved: false, on: app.db)
            let shared = try await wallpaper(collections: [first, second, pending], artist: artist, on: app.db)
            let visible = try await wallpaper(collections: [second], artist: artist, on: app.db)
            _ = try await wallpaper(collections: [pending], artist: artist, on: app.db)
            _ = try await wallpaper(collections: [], artist: artist, on: app.db)

            try await app.testing().test(.GET, "v1/wallpapers/discover") { response async throws in
                #expect(response.status == .ok)
                let items = try response.content.decode([WallpaperDTOV1].self)
                #expect(items.count == 2)
                #expect(Set(items.compactMap(\.id)) == Set([shared, visible].compactMap(\.id)))
                let dto = try #require(items.first { $0.id == shared.id })
                #expect(dto.artists?.map(\.id) == [artist.id])
                #expect(dto.imageURL == shared.imageURL && dto.proxyImageURL == shared.proxyImageURL)
                #expect(dto.tags == shared.tags && dto.keywords == shared.keywords)
                #expect(Set(dto.collections?.compactMap(\.id) ?? []) == Set([first, second].compactMap(\.id)))
                #expect(dto.collections?.allSatisfy { $0.isApproved == true && $0.wallpapers == nil } == true)
                #expect(dto.collections?.allSatisfy { $0.artists.map(\.id) == [artist.id] } == true)
            }
            first.isApproved = false
            second.isApproved = false
            try await first.save(on: app.db)
            try await second.save(on: app.db)
            try await app.testing().test(.GET, "v1/wallpapers/discover") { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode([WallpaperDTOV1].self).isEmpty)
            }
        }
    }

    @Test("Discover caps a whole-catalog sample at 20 unique wallpapers")
    func sampleLimit() async throws {
        try await withBackendApp { app in
            let first = try await collection("First", approved: true, on: app.db)
            let second = try await collection("Second", approved: true, on: app.db)
            var ids = Set<UUID>()
            for _ in 0..<25 {
                let wall = try await wallpaper(collections: [first, second], on: app.db)
                ids.insert(try wall.requireID())
            }
            let firstResponse = try await app.testing().sendRequest(.GET, "v1/wallpapers/discover")
            #expect(firstResponse.status == .ok)
            let items = try firstResponse.content.decode([WallpaperDTOV1].self)
            let selected = Set(items.compactMap(\.id))
            #expect(items.count == 20 && selected.count == 20)
            #expect(selected.isSubset(of: ids))
            let secondResponse = try await app.testing().sendRequest(.GET, "v1/wallpapers/discover?unused=value")
            #expect(secondResponse.status == .ok)
            #expect(try secondResponse.content.decode([WallpaperDTOV1].self).map(\.id) == items.map(\.id))
            #expect(await app.publicDatabaseReadCache.discovery.statistics.loads == 1)
            #expect(await app.publicDatabaseReadCache.discovery.statistics.hits == 1)
        }
    }

    private func collection(_ name: String, approved: Bool, on db: any Database) async throws -> WallpaperCollection {
        let collection = WallpaperCollection(name: name, isExclusive: false, aiUse: "none", tags: [], isApproved: approved)
        try await collection.create(on: db)
        return collection
    }

    private func wallpaper(collections: [WallpaperCollection], artist: User? = nil,
                           on db: any Database) async throws -> Wallpaper {
        let wallpaper = Wallpaper(name: "Discover wallpaper", imageURL: URL(string: "https://example.com/original.png")!,
                                  proxyImageURL: URL(string: "https://example.com/preview.png")!,
                                  aiUse: "none", tags: ["Original"], keywords: ["Discover"])
        try await wallpaper.create(on: db)
        if let artist { try await wallpaper.$artists.attach(artist, on: db) }
        for collection in collections { try await wallpaper.$collections.attach(collection, on: db) }
        return wallpaper
    }
}
