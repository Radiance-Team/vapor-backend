@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: User profiles and credited catalog", .serialized)
struct V1UserCatalogTests {
    
    @Test("User profile routes do not embed catalog relationships")
    func userProfilesAreLightweight() async throws {
        try await withBackendApp { app in
            let fixture = try await seedCatalogFixture(on: app.db)
            
            try await app.testing().test(.GET, "v1/users/\(fixture.artist.requireID())") { response async throws in
                #expect(response.status == .ok)
                let body = response.body.string
                #expect(!body.contains("\"wallpapers\""))
                #expect(!body.contains("\"collections\""))
                
                let dto = try response.content.decode(UserDTOV1.self)
                #expect(dto.id == fixture.artist.id)
                #expect(dto.authorizedPublishers == nil)
            }
            
            try await app.testing().test(
                .GET,
                "v1/me",
                beforeRequest: { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: fixture.apiKey)
                },
                afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let body = response.body.string
                    #expect(!body.contains("\"wallpapers\""))
                    #expect(!body.contains("\"collections\""))
                    
                    let dto = try response.content.decode(UserDTOV1.self)
                    #expect(dto.id == fixture.artist.id)
                    #expect(dto.authorizedPublishers?.map(\.id) == [fixture.publisher.id])
                }
            )
        }
    }
    
    @Test("User wallpaper pages are paginated summaries")
    func userWallpaperPagesArePaginated() async throws {
        try await withBackendApp { app in
            let fixture = try await seedCatalogFixture(on: app.db)
            
            try await app.testing().test(
                .GET,
                "v1/users/\(fixture.artist.requireID())/wallpapers?per=2&page=1"
            ) { response async throws in
                #expect(response.status == .ok)
                let page = try response.content.decode(Page<WallpaperSummaryDTOV1>.self)
                #expect(page.items.count == 2)
                #expect(page.metadata.page == 1)
                #expect(page.metadata.per == 2)
                #expect(page.metadata.total == 3)
                #expect(page.items.map(\.id) == fixture.wallpapers.reversed().prefix(2).map(\.id))
            }
            
            try await app.testing().test(
                .GET,
                "v1/me/wallpapers?per=2&page=1",
                beforeRequest: { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: fixture.apiKey)
                },
                afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperSummaryDTOV1>.self)
                    #expect(page.items.count == 2)
                    #expect(page.metadata.total == 3)
                    #expect(page.items.map(\.id) == fixture.wallpapers.reversed().prefix(2).map(\.id))
                }
            )
        }
    }
    
    @Test("User collection pages are distinct paginated summaries")
    func userCollectionPagesAreDistinctAndPaginated() async throws {
        try await withBackendApp { app in
            let fixture = try await seedCatalogFixture(on: app.db)
            try await fixture.collections[1].appendWallpaper(fixture.wallpapers[0], on: app.db)
            
            try await app.testing().test(
                .GET,
                "v1/users/\(fixture.artist.requireID())/collections?per=2&page=1"
            ) { response async throws in
                #expect(response.status == .ok)
                let page = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                #expect(page.items.count == 2)
                #expect(page.metadata.page == 1)
                #expect(page.metadata.per == 2)
                #expect(page.metadata.total == 2)
                #expect(page.items.map(\.id) == fixture.collections.reversed().map(\.id))
                #expect(page.items.map { $0.wallpapers?.count } == [2, 2])
            }
            
            try await app.testing().test(
                .GET,
                "v1/me/collections?per=2&page=1",
                beforeRequest: { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: fixture.apiKey)
                },
                afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                    #expect(page.items.count == 2)
                    #expect(page.metadata.total == 2)
                    #expect(page.items.map(\.id) == fixture.collections.reversed().map(\.id))
                    #expect(page.items.map { $0.wallpapers?.count } == [2, 2])
                }
            )
            for pageNumber in 1...3 {
                try await app.testing().test(.GET, "v1/users/\(fixture.artist.requireID())/collections?per=1&page=\(pageNumber)") { response async throws in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                    #expect(page.metadata.total == 2)
                    let expectedIDs = Array(fixture.collections.reversed().dropFirst(pageNumber - 1).prefix(1).map(\.id))
                    #expect(page.items.map(\.id) == expectedIDs)
                }
            }
        }
    }
    
    @Test("Public artist pages exclude unpublished credit while the artist can see it in their own catalog")
    func privateCreditVisibility() async throws {
        try await withBackendApp { app in
            let fixture = try await seedCatalogFixture(on: app.db)
            let hidden = Wallpaper(name: "Private artwork", imageURL: url("hidden.png"), proxyImageURL: url("hidden-thumb.png"),
                                   aiUse: "none", tags: [], keywords: [])
            try await hidden.create(on: app.db)
            try await hidden.$artists.attach(fixture.artist, on: app.db)
            let pending = WallpaperCollection(name: "Private collection", isExclusive: false, aiUse: "none", tags: [])
            try await pending.create(on: app.db)
            try await pending.appendWallpaper(hidden, on: app.db)
            // The approved artwork still counts once publicly even though it also belongs to a private collection.
            try await pending.appendWallpaper(fixture.wallpapers[0], on: app.db)
            let artistID = try fixture.artist.requireID()
            for (prefix, token, total) in [("v1/users/\(artistID)", nil, 3), ("v1/me", fixture.apiKey as String?, 4)] {
                try await app.testing().test(.GET, "\(prefix)/wallpapers?per=10", beforeRequest: {
                    if let token { $0.headers.bearerAuthorization = .init(token: token) }
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperSummaryDTOV1>.self)
                    #expect(page.metadata.total == total)
                    #expect(page.items.contains { $0.id == hidden.id } == (token != nil))
                })
            }
            for (prefix, token, total) in [("v1/users/\(artistID)", nil, 2), ("v1/me", fixture.apiKey as String?, 3)] {
                try await app.testing().test(.GET, "\(prefix)/collections?per=10", beforeRequest: {
                    if let token { $0.headers.bearerAuthorization = .init(token: token) }
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperCollectionDTOV1>.self)
                    #expect(page.metadata.total == total)
                    #expect(page.items.contains { $0.id == pending.id } == (token != nil))
                })
            }
        }
    }

    private func seedCatalogFixture(on db: any Database) async throws -> CatalogFixture {
        let publisher = User(
            clerkID: "publisher-clerk-id",
            name: "Publisher",
            imageURL: url("publisher.png"),
            color: "#ffffff",
            roles: [.artist],
            isTeamMember: true
        )
        try await publisher.save(on: db)
        
        let artist = User(
            clerkID: "artist-clerk-id",
            name: "Artist",
            imageURL: url("artist.png"),
            color: "#000000",
            roles: [.artist],
            isTeamMember: true,
            authorizedPublishers: [try publisher.requireID()]
        )
        try await artist.save(on: db)
        
        let apiKey = "sk_test_fast_user_profiles"
        let accessKey = try User.AccessKey(name: "Tests", key: apiKey)
        accessKey.$user.id = try artist.requireID()
        try await accessKey.save(on: db)
        
        let wallpapers = try await (0..<3).asyncMap { index in
            let wallpaper = Wallpaper(
                lastUpdateDate: Date(timeIntervalSince1970: TimeInterval((index + 1) * 86_400)),
                name: "Wallpaper \(index)",
                imageURL: url("wallpaper-\(index).png"),
                proxyImageURL: url("wallpaper-\(index)-proxy.png"),
                aiUse: "none",
                tags: ["tag-\(index)"],
                keywords: ["keyword-\(index)"]
            )
            try await wallpaper.save(on: db)
            try await Wallpaper.query(on: db).filter(\.$id == wallpaper.requireID())
                .set(\.$lastUpdateDate, to: Date(timeIntervalSince1970: Double(index + 1) * 86_400)).update()
            try await wallpaper.$artists.attach(artist, on: db)
            return wallpaper
        }
        
        let collections = try await (0..<2).asyncMap { index in
            let collection = WallpaperCollection(
                lastUpdateDate: Date(timeIntervalSince1970: TimeInterval((index + 1) * 86_400)),
                name: "Collection \(index)",
                isExclusive: false,
                aiUse: "none",
                tags: ["collection-\(index)"],
                isApproved: true
            )
            try await collection.save(on: db)
            try await WallpaperCollection.query(on: db).filter(\.$id == collection.requireID())
                .set(\.$lastUpdateDate, to: Date(timeIntervalSince1970: Double(index + 1) * 86_400)).update()
            return collection
        }
        
        try await collections[0].$wallpapers.attach(wallpapers[0], on: db)
        try await collections[0].$wallpapers.attach(wallpapers[1], on: db)
        try await collections[1].$wallpapers.attach(wallpapers[2], on: db)
        
        return CatalogFixture(
            artist: artist,
            publisher: publisher,
            apiKey: apiKey,
            wallpapers: wallpapers,
            collections: collections
        )
    }
    
    private func url(_ path: String) -> URL {
        URL(string: "https://example.com/\(path)")!
    }
}

private struct CatalogFixture {
    let artist: User
    let publisher: User
    let apiKey: String
    let wallpapers: [Wallpaper]
    let collections: [WallpaperCollection]
}
