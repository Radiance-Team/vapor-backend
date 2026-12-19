@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Wallpaper search", .serialized)
struct V1WallpaperSearchTests {
    private let fixture = ImportedUserFixture()

    @Test("Search respects publication, token grouping and response metadata")
    func matchingAndVisibility() async throws {
        try await fixture.withApp { app in
            let north = try await artist("Aurora North", on: app.db)
            let east = try await artist("Solar East", on: app.db)
            let lunar = WallpaperCollection(name: "Lunar Coast", isExclusive: true, aiUse: "none", tags: ["Original"],
                                            isApproved: true, collectionDescription: "Collection description",
                                            collectionWallpaperSize: .init(width: 120, height: 240),
                                            adventOfWallpaperDetails: .init(year: 2025, day: 3))
            try await lunar.create(on: app.db)
            let river = try await collection("River Hills", approved: true, on: app.db)
            let pending = try await collection("Aurora North", approved: false, on: app.db)
            let tagged = try await wallpaper(tags: ["Blue Sea"], keywords: ["Sunset", "Lunar Coast"], artists: [north],
                                             collections: [lunar, pending], on: app.db)
            let plain = try await wallpaper(artists: [east], collections: [lunar, river], on: app.db)
            let shared = try await wallpaper(artists: [north, east], collections: [lunar], on: app.db)
            let accentedArtist = try await artist("Étoile Artist", on: app.db)
            let accentedCollection = try await collection("Été", approved: true, on: app.db)
            let accented = try await wallpaper(artists: [accentedArtist], collections: [accentedCollection], on: app.db)
            _ = try await wallpaper(tags: ["Blue Sea"], keywords: ["Sunset"], artists: [north],
                                    collections: [pending], on: app.db)

            for (query, expected) in [
                // Short queries are accepted and retain substring matching and publication filtering.
                ("a", [tagged, plain, shared, accented]),
                ("A", [tagged, plain, shared, accented]),
                ("%20", [tagged, plain, shared, accented]),
                ("%C3%89", [accented]),
                ("z", []),
                ("AURORA%20north", [tagged, shared]),
                ("lunar--COAST", [tagged, plain, shared]),
                ("BLUE%20sunset", [tagged]),
                ("lu", [tagged, plain, shared]),
                ("north%20east", [shared]),
                ("lunar%20river", [plain]),
                ("blue%20north", [tagged]),
                ("lunar%20north", [tagged, shared]),
                ("blue%20absent", []),
                ("%C3%89TO", [accented]),
                ("%C3%A9t%C3%A9", [accented]),
                ("title", []),
                ("absent", [])
            ] {
                try await app.testing().test(.GET, "v1/wallpapers/search?q=\(query)") { response in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperDTOV1>.self)
                    #expect(Set(page.items.compactMap(\.id)) == Set(expected.compactMap(\.id)))
                    #expect(page.metadata.total == expected.count)
                    #expect(page.items.allSatisfy { $0.collections?.allSatisfy { $0.isApproved == true } == true })
                }
            }
            // Set matching timestamps without model hooks because creation updates them automatically.
            try await Wallpaper.query(on: app.db)
                .set(\.$lastUpdateDate, to: Date(timeIntervalSince1970: 1_700_000_000)).update()
            let expectedIDs = [tagged, plain, shared].compactMap(\.id).sorted { $0.uuidString < $1.uuidString }
            for pageNumber in 1...3 {
                try await app.testing().test(.GET, "v1/wallpapers/search?q=lunar&per=1&page=\(pageNumber)") { response in
                    let page = try response.content.decode(Page<WallpaperDTOV1>.self)
                    #expect(page.metadata.total == 3)
                    #expect(page.items.map(\.id) == [expectedIDs[pageNumber - 1]])
                }
            }
            for (parameters, pageNumber, per, count) in [
                ("page=0&per=0", 1, 1, 1),
                ("page=-2&per=-5", 1, 1, 1),
                ("page=4&per=1", 4, 1, 0)
            ] {
                try await app.testing().test(.GET, "v1/wallpapers/search?q=lunar&\(parameters)") { response in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperDTOV1>.self)
                    #expect(page.metadata.page == pageNumber && page.metadata.per == per && page.metadata.total == 3)
                    #expect(page.items.count == count)
                }
            }
            try await app.testing().test(.GET, "v1/wallpapers/search?q=blue") { response in
                let dto = try #require(response.content.decode(Page<WallpaperDTOV1>.self).items.first)
                #expect(dto.artists?.map(\.id) == [north.id])
                #expect(dto.tags == tagged.tags && dto.keywords == tagged.keywords)
                let summary = try #require(dto.collections?.first)
                #expect(summary.id == lunar.id)
                #expect(Set(summary.artists.compactMap(\.id)) == Set([north, east].compactMap(\.id)))
                #expect(summary.wallpapers == nil)
                #expect(summary.description == "Collection description" && summary.isExclusive)
                #expect(summary.tags == lunar.tags)
                #expect(summary.collectionWallpaperSize == .init(width: 120, height: 240))
                #expect(summary.adventOfWallpaperDetails == .init(year: 2025, day: 3))
            }
            for query in ["---", "a%20b"] {
                try await app.testing().test(.GET, "v1/wallpapers/search?q=\(query)") { response in
                    #expect(response.status == .badRequest)
                }
            }
            lunar.isApproved = false
            try await lunar.save(on: app.db)
            east.name = "Renamed Person"
            try await east.save(on: app.db)
            for (query, expected) in [("lunar", []), ("blue", []), ("solar", []), ("renamed", [plain])] {
                try await app.testing().test(.GET, "v1/wallpapers/search?q=\(query)") { response in
                    let page = try response.content.decode(Page<WallpaperDTOV1>.self)
                    #expect(page.metadata.total == expected.count)
                    #expect(Set(page.items.compactMap(\.id)) == Set(expected.compactMap(\.id)))
                }
            }
        }
    }

    @Test("Search matches vision tags at word starts, combined with other metadata, and waiting wallpapers by their other fields")
    func visionTags() async throws {
        try await fixture.withApp { app in
            let artist = try await artist("Credit", on: app.db)
            let collection = try await collection("Published", approved: true, on: app.db)
            let tagged = try await wallpaper(tags: ["Original"], artists: [artist], collections: [collection], on: app.db)
            let waiting = try await wallpaper(tags: ["Original"], artists: [artist], collections: [collection], on: app.db)
            try await Wallpaper.query(on: app.db).filter(\.$id == tagged.requireID())
                .set(\.$visionTagsString, to: "glass,blue sky,scarlet").update()
            #expect(try await Wallpaper.find(waiting.id, on: app.db)?.visionTags == nil)
            try await expectSearch("glass", total: 1, on: app)
            try await expectSearch("original%20sky", total: 1, on: app)
            try await expectSearch("car", total: 0, on: app)
            try await expectSearch("original", total: 2, on: app)
        }
    }

    @Test("Search retains legacy metadata fallbacks without changing the stored values")
    func metadataCompatibility() async throws {
        try await fixture.withApp { app in
            let artist = try await artist("Credit", on: app.db)
            let collection = try await collection("Published", approved: true, on: app.db)
            let wall = try await wallpaper(tags: ["Mixed Case", "A,B"], keywords: ["iOS"],
                                           artists: [artist], collections: [collection], on: app.db)
            try await Wallpaper.query(on: app.db).filter(\.$id == wall.requireID())
                .set(\.$tagsString, to: nil).set(\.$keywordsString, to: "").update()
            try await expectSearch("mixed%20ios", total: 1, on: app)
            let stored = try #require(try await Wallpaper.find(wall.id, on: app.db))
            #expect(stored.tagsString == nil && stored.keywordsString == "")
            #expect(stored.storedTags == ["Mixed Case", "A,B"] && stored.storedKeywords == ["iOS"])
            try await Wallpaper.query(on: app.db).filter(\.$id == wall.requireID())
                .set(\.$tagsString, to: "Override").set(\.$keywordsString, to: "New Word").update()
            try await expectSearch("override%20word", total: 1, on: app)
            try await expectSearch("mixed", total: 0, on: app)
            try await Wallpaper.query(on: app.db).filter(\.$id == wall.requireID())
                .set(\.$tagsString, to: "").set(\.$storedTags, to: ["Changed Array"])
                .set(\.$keywordsString, to: nil).update()
            try await expectSearch("changed%20ios", total: 1, on: app)
            try await expectSearch("override", total: 0, on: app)
        }
    }

    @Test("Search query work does not grow per result or per collection member")
    func boundedQueries() async throws {
        try await fixture.withApp { app in
            let artist = try await artist("Artist", on: app.db)
            let collection = try await collection("Collection", approved: true, on: app.db)
            for _ in 0..<12 {
                _ = try await wallpaper(tags: ["Needle"], artists: [artist], collections: [collection], on: app.db)
            }
            func queryCount(per: Int) async throws -> Int {
                let request = Request(application: app, method: .GET,
                                      url: URI(string: "/v1/wallpapers/search?q=needle&per=\(per)"),
                                      on: app.eventLoopGroup.next())
                request.fluent.history.start()
                let page = try await WallpaperController().search(req: request)
                #expect(page.items.count == per && page.metadata.total == 12)
                #expect(page.items.allSatisfy { $0.artists?.map(\.id) == [artist.id] })
                return request.fluent.history.queries.count
            }
            let smallPage = try await queryCount(per: 1)
            let largePage = try await queryCount(per: 12)
            #expect(smallPage > 0)
            #expect(largePage <= smallPage, "Larger pages must not introduce per-wallpaper queries")
            for _ in 0..<12 {
                _ = try await wallpaper(artists: [artist], collections: [collection], on: app.db)
            }
            #expect(try await queryCount(per: 12) <= largePage,
                    "Hydration must not query each additional collection member")
        }
    }

    private func expectSearch(_ query: String, total: Int, on app: Application) async throws {
        try await app.testing().test(.GET, "v1/wallpapers/search?q=\(query)") { response async throws in
            #expect(response.status == .ok)
            #expect(try response.content.decode(Page<WallpaperDTOV1>.self).metadata.total == total)
        }
    }

    private func artist(_ name: String, on db: any Database) async throws -> User {
        let artist = User(name: name, imageURL: URL(string: "https://example.com/artist.png")!, color: "blue",
                          roles: [.artist], isTeamMember: false)
        try await artist.create(on: db)
        return artist
    }

    private func collection(_ name: String, approved: Bool, on db: any Database) async throws -> WallpaperCollection {
        let collection = WallpaperCollection(name: name, isExclusive: false, aiUse: "none", tags: [], isApproved: approved)
        try await collection.create(on: db)
        return collection
    }

    private func wallpaper(tags: [String] = [], keywords: [String] = [], artists: [User],
                           collections: [WallpaperCollection], on db: any Database) async throws -> Wallpaper {
        let wallpaper = Wallpaper(lastUpdateDate: Date(timeIntervalSince1970: 1_700_000_000), name: "Wallpaper title only",
                                  imageURL: URL(string: "https://example.com/image.png")!,
                                  proxyImageURL: URL(string: "https://example.com/preview.png")!,
                                  aiUse: "none", tags: tags, keywords: keywords)
        try await wallpaper.create(on: db)
        for artist in artists { try await wallpaper.$artists.attach(artist, on: db) }
        for collection in collections { try await wallpaper.$collections.attach(collection, on: db) }
        return wallpaper
    }
}
