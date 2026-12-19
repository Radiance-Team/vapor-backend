@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Public database read cache", .serialized)
struct V1PublicReadCacheTests {
    private let fixture = ImportedUserFixture()

    @Test func discoveryCachesThePublicSnapshotAndInvalidatesCatalogWrites() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            let artist = try await fixture.imported(app)
            let collection = WallpaperCollection(name: "Discover", isExclusive: false, aiUse: "none", tags: [], isApproved: true)
            try await collection.create(on: app.db)
            let wallpaper = Wallpaper(name: "Cached discovery record", imageURL: URL(string: "https://example.test/wall.png")!,
                                      proxyImageURL: URL(string: "https://example.test/proxy.png")!, aiUse: "none", tags: [], keywords: [])
            try await wallpaper.create(on: app.db)
            try await wallpaper.$artists.attach(artist, on: app.db)
            try await collection.appendWallpaper(wallpaper, on: app.db)
            let first = try await app.testing().sendRequest(.GET, "v1/wallpapers/discover",
                headers: ["Origin": "https://radiancewallpapers.com"])
            // Bulk changes outside a write fence bypass invalidation. The complete
            // discovery snapshot stays fixed until expiry or an observed catalog write.
            try await Wallpaper.query(on: app.db).filter(\.$id == wallpaper.requireID()).set(\.$name, to: "Uncached name").update()
            try await User.query(on: app.db).filter(\.$id == artist.requireID()).set(\.$name, to: "Fresh artist").update()
            try await WallpaperCollection.query(on: app.db).filter(\.$id == collection.requireID())
                .set(\.$name, to: "Fresh collection").update()
            let second = try await app.testing().sendRequest(.GET, "v1/wallpapers/discover",
                headers: ["Origin": "https://app.radiancewallpapers.com"])
            #expect(first.status == .ok && second.status == .ok)
            #expect(queryCount(first) > 0 && queryCount(second) == 0)
            #expect(second.headers.first(name: .accessControlAllowOrigin) == "https://app.radiancewallpapers.com")
            let items = try second.content.decode([WallpaperDTOV1].self)
            #expect(items.count == 1 && items.first?.name == "Cached discovery record")
            #expect(items.first?.artists?.first?.name == "Imported artist")
            #expect(items.first?.artists?.first?.authorizedPublishers == nil)
            #expect(items.first?.collections?.first?.name == "Discover")
            artist.name = "Fresh artist"
            try await artist.save(on: app.db)
            let refreshed = try await app.testing().sendRequest(.GET, "v1/wallpapers/discover")
            let updatedItems = try refreshed.content.decode([WallpaperDTOV1].self)
            #expect(queryCount(refreshed) > 0)
            #expect(updatedItems.first?.name == "Uncached name")
            #expect(updatedItems.first?.artists?.first?.name == "Fresh artist")
            #expect(updatedItems.first?.collections?.first?.name == "Fresh collection")
            collection.isApproved = false
            try await collection.save(on: app.db)
            let unpublished = try await app.testing().sendRequest(.GET, "v1/wallpapers/discover")
            #expect(try unpublished.content.decode([WallpaperDTOV1].self).isEmpty)
        }
    }

    @Test func cachesPublicDatabaseReadsAndKeepsPrivateReadsFresh() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            let user = try await fixture.imported(app, clerkID: "cache_user")
            let token = try await fixture.key(for: user, on: app)
            let path = "v1/users/\(try user.requireID())"
            let first = try await app.testing().sendRequest(.GET, path,
                headers: ["Origin": "https://radiancewallpapers.com"])
            let second = try await app.testing().sendRequest(.GET, path,
                headers: ["Origin": "https://app.radiancewallpapers.com"])
            #expect(first.status == .ok && second.status == .ok)
            #expect(queryCount(first) > queryCount(second))
            #expect(second.headers.first(name: .accessControlAllowOrigin) == "https://app.radiancewallpapers.com")

            // A bulk update bypasses model invalidation: cached public rows may remain
            // old, but private authentication and /me must read the new database value.
            try await User.query(on: app.db).filter(\.$id == user.requireID()).set(\.$name, to: "Fresh private name").update()
            for _ in 0..<2 {
                try await app.testing().test(.GET, "v1/me", headers: ["Authorization": "Bearer \(token)"]) { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(UserDTOV1.self).name == "Fresh private name")
                }
            }
            let cached = try await app.testing().sendRequest(.GET, path)
            #expect(try cached.content.decode(UserDTOV1.self).name == "Imported artist")
            user.name = "Invalidated public name"
            try await user.save(on: app.db)
            let updated = try await app.testing().sendRequest(.GET, path)
            #expect(try updated.content.decode(UserDTOV1.self).name == "Invalidated public name")
            #expect(queryCount(updated) > queryCount(cached))
        }
    }

    @Test func wallpaperPagesCacheRelationshipsAndMetadataUntilCatalogWrites() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            let artist = try await fixture.imported(app)
            let collection = WallpaperCollection(name: "Blue collection", isExclusive: false, aiUse: "none",
                                                 tags: [], isApproved: true)
            try await collection.create(on: app.db)
            var ids: [UUID] = []
            for _ in 0..<5 {
                let wallpaper = try await publishedWallpaper(artist: artist, collection: collection, on: app.db)
                ids.append(try wallpaper.requireID())
            }
            // Tied timestamps must not make pagination depend on database row order.
            try await Wallpaper.query(on: app.db)
                .set(\.$lastUpdateDate, to: Date(timeIntervalSince1970: 1_700_000_000)).update()
            let expected = ids.sorted { $0.uuidString < $1.uuidString }
            let paths = ["v1/wallpapers?per=2&page=1", "v1/wallpapers/search?q=BLUE%20blue&per=2&page=1"]
            let equivalentPaths = ["v1/wallpapers?unused=value&page=0&per=2",
                                   "v1/wallpapers/search?page=0&per=2&q=blue"]
            for (path, equivalent) in zip(paths, equivalentPaths) {
                let cold = try await app.testing().sendRequest(.GET, path)
                let warm = try await app.testing().sendRequest(.GET, equivalent,
                    headers: ["Origin": "https://app.radiancewallpapers.com"])
                #expect(cold.status == .ok && warm.status == .ok)
                #expect(queryCount(cold) > 0 && queryCount(warm) == 0)
                #expect(warm.headers.first(name: .accessControlAllowOrigin) == "https://app.radiancewallpapers.com")
                let page = try warm.content.decode(Page<WallpaperDTOV1>.self)
                #expect(page.metadata.page == 1 && page.metadata.per == 2 && page.metadata.total == 5)
                #expect(page.items.map(\.id) == expected.prefix(2).map(Optional.some))
                #expect(page.items.allSatisfy { $0.artists?.first?.name == "Imported artist" })
                #expect(page.items.allSatisfy { $0.collections?.first?.name == "Blue collection" })
                #expect(page.items.allSatisfy { $0.collections?.first?.wallpapers == nil })
            }
            for base in ["v1/wallpapers?", "v1/wallpapers/search?q=blue&"] {
                let next = try await app.testing().sendRequest(.GET, base + "per=2&page=2")
                let nextPage = try next.content.decode(Page<WallpaperDTOV1>.self)
                #expect(nextPage.items.map(\.id) == expected.dropFirst(2).prefix(2).map(Optional.some))
                let empty = try await app.testing().sendRequest(.GET, base + "per=2&page=4")
                let emptyPage = try empty.content.decode(Page<WallpaperDTOV1>.self)
                #expect(emptyPage.items.isEmpty && emptyPage.metadata.total == 5)
                let emptyHit = try await app.testing().sendRequest(.GET, base + "page=4&per=2")
                #expect(queryCount(emptyHit) == 0)
                let invalid = try await app.testing().sendRequest(.GET, base + "per=invalid&page=1")
                #expect(invalid.status == .badRequest)
            }
            artist.name = "Updated artist"
            try await artist.save(on: app.db)
            for path in paths {
                let refreshed = try await app.testing().sendRequest(.GET, path)
                let page = try refreshed.content.decode(Page<WallpaperDTOV1>.self)
                #expect(queryCount(refreshed) > 0)
                #expect(page.items.allSatisfy { $0.artists?.first?.name == "Updated artist" })
            }
            let added = try await publishedWallpaper(artist: artist, collection: collection, on: app.db)
            for path in paths {
                let response = try await app.testing().sendRequest(.GET, path)
                let page = try response.content.decode(Page<WallpaperDTOV1>.self)
                #expect(page.metadata.total == 6 && page.items.first?.id == added.id)
            }
            collection.isApproved = false
            try await collection.save(on: app.db)
            for path in paths {
                let response = try await app.testing().sendRequest(.GET, path)
                let page = try response.content.decode(Page<WallpaperDTOV1>.self)
                #expect(page.items.isEmpty && page.metadata.total == 0)
            }
        }
    }

    @Test func wallpaperListingQueryWorkDoesNotGrowPerResultOrCollectionMember() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            let artist = try await fixture.imported(app)
            let collection = WallpaperCollection(name: "Batch listing", isExclusive: false, aiUse: "none",
                                                 tags: [], isApproved: true)
            try await collection.create(on: app.db)
            for _ in 0..<12 { _ = try await publishedWallpaper(artist: artist, collection: collection, on: app.db) }
            let small = try await app.testing().sendRequest(.GET, "v1/wallpapers?per=1")
            let large = try await app.testing().sendRequest(.GET, "v1/wallpapers?per=12")
            #expect(queryCount(small) > 0 && queryCount(large) <= queryCount(small))
            #expect(try large.content.decode(Page<WallpaperDTOV1>.self).items.count == 12)
            for _ in 0..<12 { _ = try await publishedWallpaper(artist: artist, collection: collection, on: app.db) }
            let expanded = try await app.testing().sendRequest(.GET, "v1/wallpapers?per=12")
            let page = try expanded.content.decode(Page<WallpaperDTOV1>.self)
            #expect(queryCount(expanded) <= queryCount(large))
            #expect(page.items.count == 12 && page.metadata.total == 24)
            #expect(page.items.allSatisfy { $0.collections?.first?.artists.map(\.id) == [artist.id] })
        }
    }

    @Test func wallpaperDetailsCacheRelationshipsAndInvalidatePublicationChanges() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            let user = try await fixture.imported(app)
            let collection = WallpaperCollection(name: "Published", isExclusive: false, aiUse: "none", tags: [], isApproved: true)
            try await collection.create(on: app.db)
            let wallpaper = Wallpaper(name: "Cached wallpaper", imageURL: URL(string: "https://example.test/wall.png")!,
                                      proxyImageURL: URL(string: "https://example.test/proxy.png")!, aiUse: "none", tags: [], keywords: [])
            try await wallpaper.create(on: app.db)
            try await wallpaper.$artists.attach(user, on: app.db)
            try await collection.appendWallpaper(wallpaper, on: app.db)
            let path = "v1/wallpapers/\(try wallpaper.requireID())"
            let first = try await app.testing().sendRequest(.GET, path)
            // Unobserved bulk updates leave the complete database snapshot fixed.
            // An observed model write refreshes both primary rows and relationships.
            try await User.query(on: app.db).filter(\.$id == user.requireID()).set(\.$name, to: "New artist name").update()
            let second = try await app.testing().sendRequest(.GET, path)
            #expect(first.status == .ok && second.status == .ok)
            #expect(queryCount(first) > 0 && queryCount(second) == 0)
            #expect(try second.content.decode(WallpaperDTOV1.self).artists?.first?.name == "Imported artist")
            user.name = "New artist name"
            try await user.save(on: app.db)
            let refreshed = try await app.testing().sendRequest(.GET, path)
            #expect(queryCount(refreshed) > 0)
            #expect(try refreshed.content.decode(WallpaperDTOV1.self).artists?.first?.name == "New artist name")
            collection.isApproved = false
            try await collection.save(on: app.db)
            try await app.testing().test(.GET, path) { #expect($0.status == .notFound) }
        }
    }

    @Test func equivalentQueryURLsShareValidatedDatabaseReads() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            _ = try await fixture.imported(app)
            let first = try await app.testing().sendRequest(.GET, "v1/users?page=1&per=5")
            let reordered = try await app.testing().sendRequest(.GET, "v1/users?unused=value&per=5&page=1")
            let normalized = try await app.testing().sendRequest(.GET, "v1/users?per=5&page=0")
            #expect(first.status == .ok && reordered.status == .ok && normalized.status == .ok)
            #expect(queryCount(first) > queryCount(reordered))
            #expect(queryCount(reordered) == queryCount(normalized))
            let nextPage = try await app.testing().sendRequest(.GET, "v1/users?page=2&per=5")
            #expect(queryCount(nextPage) > queryCount(normalized))
            #expect(try nextPage.content.decode(Page<UserDTOV1>.self).metadata.page == 2)
            let invalid = try await app.testing().sendRequest(.GET, "v1/users?per=invalid&page=1")
            #expect(invalid.status == .badRequest)
        }
    }

    @Test func failedHTTPWritesInvalidateCommittedBulkUpdates() async throws {
        try await fixture.withApp { app in
            let user = try await fixture.imported(app)
            let userID = try user.requireID()
            app.post("cache-test", "failed-write") { req async throws -> HTTPStatus in
                try await User.query(on: req.db).filter(\.$id == userID)
                    .set(\.$name, to: "Committed before failure").update()
                throw Abort(.conflict)
            }
            let path = "v1/users/\(userID)"
            _ = try await app.testing().sendRequest(.GET, path)
            let failure = try await app.testing().sendRequest(.POST, "cache-test/failed-write")
            #expect(failure.status == .conflict)
            let updated = try await app.testing().sendRequest(.GET, path)
            #expect(try updated.content.decode(UserDTOV1.self).name == "Committed before failure")
        }
    }

    @Test func collectionAndArtistSnapshotsRefreshOrderedContentsAndCredits() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            let artist = try await fixture.imported(app, clerkID: "catalog_cache_artist")
            let token = try await fixture.key(for: artist, on: app)
            let collection = WallpaperCollection(name: "Public collection", isExclusive: false, aiUse: "none",
                                                 tags: ["Blue"], isApproved: true)
            try await collection.create(on: app.db)
            let first = try await publishedWallpaper(artist: artist, collection: collection, on: app.db)
            let second = try await publishedWallpaper(artist: artist, collection: collection, on: app.db)
            let artistID = try artist.requireID()
            let paths = ["v1/collections/\(try collection.requireID())", "v1/collections?per=10&tag=BLUE",
                         "v1/users/\(artistID)/collections?per=10", "v1/users/\(artistID)/wallpapers?per=10"]
            for path in paths {
                let cold = try await app.testing().sendRequest(.GET, path)
                let warm = try await app.testing().sendRequest(.GET, path,
                    headers: ["Origin": "https://app.radiancewallpapers.com"])
                #expect(cold.status == .ok && warm.status == .ok)
                #expect(queryCount(cold) > 0 && queryCount(warm) == 0)
                #expect(warm.headers.first(name: .accessControlAllowOrigin) == "https://app.radiancewallpapers.com")
                #expect(!warm.body.string.contains("authorizedPublishers"))
            }
            let equivalent = try await app.testing().sendRequest(.GET, "v1/collections?tag=blue&page=0&per=10&unused=value")
            #expect(queryCount(equivalent) == 0)
            // Private catalog reads must remain fresh even when public graphs are warm.
            try await Wallpaper.query(on: app.db).filter(\.$id == first.requireID()).set(\.$name, to: "Fresh private wallpaper").update()
            let privatePage = try await app.testing().sendRequest(.GET, "v1/me/wallpapers?per=10",
                headers: ["Authorization": "Bearer \(token)"])
            #expect(privatePage.status == .ok)
            #expect(try privatePage.content.decode(Page<WallpaperSummaryDTOV1>.self).items
                .first { $0.id == first.id }?.name == "Fresh private wallpaper")
            let unchanged = try await app.testing().sendRequest(.GET, paths[0])
            #expect(try unchanged.content.decode(WallpaperCollectionDTOV1.self).wallpapers?.first?.name == "Blue wallpaper")
            // Swapping membership order is an observed catalog write.
            let memberships = try await collection.orderedWallpaperMemberships(on: app.db)
            memberships[0].order = 1
            memberships[1].order = 0
            try await memberships[0].save(on: app.db)
            try await memberships[1].save(on: app.db)
            artist.name = "Updated credit"
            try await artist.save(on: app.db)
            for path in paths.prefix(3) {
                let response = try await app.testing().sendRequest(.GET, path)
                let dto = try path == paths[0] ? response.content.decode(WallpaperCollectionDTOV1.self)
                    : #require(response.content.decode(Page<WallpaperCollectionDTOV1>.self).items.first)
                #expect(dto.wallpapers?.map(\.id) == [second.id, first.id])
                #expect(dto.wallpapers?.last?.name == "Fresh private wallpaper")
                #expect(dto.artists.map(\.name) == ["Updated credit"])
            }
            let artistPage = try await app.testing().sendRequest(.GET, paths[3])
            #expect(try artistPage.content.decode(Page<WallpaperSummaryDTOV1>.self).items
                .allSatisfy { $0.artists.first?.name == "Updated credit" })
            // The HTTP write fence covers the bulk delete used by Fluent detach.
            app.post("cache-test", "detach-credit") { req async throws -> HTTPStatus in
                try await second.$artists.detach(artist, on: req.db)
                return .noContent
            }
            #expect(try await app.testing().sendRequest(.POST, "cache-test/detach-credit").status == .noContent)
            let afterDetach = try await app.testing().sendRequest(.GET, paths[3])
            #expect(try afterDetach.content.decode(Page<WallpaperSummaryDTOV1>.self).metadata.total == 1)
            collection.isApproved = false
            try await collection.save(on: app.db)
            #expect(try await app.testing().sendRequest(.GET, paths[0]).status == .notFound)
            for path in [paths[1], paths[2]] {
                let response = try await app.testing().sendRequest(.GET, path)
                #expect(try response.content.decode(Page<WallpaperCollectionDTOV1>.self).metadata.total == 0)
            }
            let hiddenWallpapers = try await app.testing().sendRequest(.GET, paths[3])
            #expect(try hiddenWallpapers.content.decode(Page<WallpaperSummaryDTOV1>.self).metadata.total == 0)
        }
    }

    @Test func collectionSnapshotQueryWorkDoesNotGrowWithPageOrMembershipCount() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            let artist = try await fixture.imported(app)
            var collections: [WallpaperCollection] = []
            for index in 0..<5 {
                let collection = WallpaperCollection(name: "Collection \(index)", isExclusive: false, aiUse: "none",
                                                     tags: [], isApproved: true)
                try await collection.create(on: app.db)
                _ = try await publishedWallpaper(artist: artist, collection: collection, on: app.db)
                collections.append(collection)
            }
            let small = try await app.testing().sendRequest(.GET, "v1/collections?per=1")
            let large = try await app.testing().sendRequest(.GET, "v1/collections?per=5")
            #expect(queryCount(small) > 0 && queryCount(large) <= queryCount(small))
            let detail = "v1/collections/\(try collections[0].requireID())"
            let before = try await app.testing().sendRequest(.GET, detail)
            for _ in 0..<8 {
                _ = try await publishedWallpaper(artist: artist, collection: collections[0], on: app.db)
            }
            let expanded = try await app.testing().sendRequest(.GET, detail)
            #expect(queryCount(expanded) <= queryCount(before))
            #expect(try expanded.content.decode(WallpaperCollectionDTOV1.self).wallpapers?.count == 9)
            let warm = try await app.testing().sendRequest(.GET, detail)
            #expect(queryCount(warm) == 0)
        }
    }

    @Test func artistSnapshotExistenceAndErrorsAreValidatedWithoutCachingFailures() async throws {
        try await fixture.withApp { app in
            app.middleware.use(CacheQueryProbe(), at: .beginning)
            let artist = try await fixture.imported(app)
            let artistID = try artist.requireID()
            for kind in ["wallpapers", "collections"] {
                let path = "v1/users/\(artistID)/\(kind)"
                let cold = try await app.testing().sendRequest(.GET, path)
                let warm = try await app.testing().sendRequest(.GET, path)
                #expect(cold.status == .ok && warm.status == .ok && queryCount(warm) == 0)
                #expect(try await app.testing().sendRequest(.GET, "v1/users/invalid/\(kind)").status == .badRequest)
                #expect(try await app.testing().sendRequest(.GET, "\(path)?per=invalid").status == .badRequest)
                let missingPath = "v1/users/\(UUID())/\(kind)"
                let missing = try await app.testing().sendRequest(.GET, missingPath)
                let retry = try await app.testing().sendRequest(.GET, missingPath)
                #expect(missing.status == .notFound && retry.status == .notFound && queryCount(retry) > 0)
            }
            try await artist.delete(on: app.db)
            for kind in ["wallpapers", "collections"] {
                #expect(try await app.testing().sendRequest(.GET, "v1/users/\(artistID)/\(kind)").status == .notFound)
            }
        }
    }

    private func queryCount(_ response: TestingHTTPResponse) -> Int {
        Int(response.headers.first(name: "X-Test-Query-Count") ?? "-1") ?? -1
    }

    private func publishedWallpaper(artist: User, collection: WallpaperCollection,
                                    on db: any Database) async throws -> Wallpaper {
        let wallpaper = Wallpaper(name: "Blue wallpaper", imageURL: URL(string: "https://example.test/wall.png")!,
                                  proxyImageURL: URL(string: "https://example.test/proxy.png")!,
                                  aiUse: "none", tags: ["Blue"], keywords: [])
        try await wallpaper.create(on: db)
        try await wallpaper.$artists.attach(artist, on: db)
        try await collection.appendWallpaper(wallpaper, on: db)
        return wallpaper
    }
}

private struct CacheQueryProbe: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        request.fluent.history.start()
        let response = try await next.respond(to: request)
        response.headers.replaceOrAdd(name: "X-Test-Query-Count", value: String(request.fluent.history.queries.count))
        return response
    }
}
