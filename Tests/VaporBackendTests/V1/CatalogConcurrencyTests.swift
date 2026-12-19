@testable import VaporBackend
import Fluent
import FluentPostgresDriver
import NIOPosix
import SQLKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Catalog concurrency", .serialized)
struct V1CatalogConcurrencyTests {
    @Test("An announcement edit waiting for approval rejects the newly published collection")
    func approvalAndAnnouncementEdit() async throws {
        let eventLoops = MultiThreadedEventLoopGroup(numberOfThreads: 4)
        _ = try requireTestDatabaseURL()
        let app = try await makeTestApplication(eventLoopGroupProvider: .shared(eventLoops))
        do {
            try await configure(app)
            let fixture = ImportedUserFixture()
            let owner = try await fixture.imported(app, clerkID: "announcement_race_owner")
            let ownerToken = try await fixture.key(for: owner, on: app)
            let moderator = try await fixture.imported(app, clerkID: "announcement_race_mod")
            moderator.accessRole = .moderator
            try await moderator.save(on: app.db)
            let modToken = try await fixture.key(for: moderator, on: app)
            let wall = Wallpaper(name: "Artwork", imageURL: URL(string: "https://example.com/a.png")!,
                                 proxyImageURL: URL(string: "https://example.com/b.png")!, aiUse: "none", tags: [], keywords: [])
            wall.ownerID = try owner.requireID()
            try await wall.create(on: app.db)
            try await wall.$artists.attach(owner, on: app.db)
            let collection = WallpaperCollection(name: "Under review", isExclusive: false, aiUse: "none", tags: [])
            collection.ownerID = try owner.requireID()
            collection.reviewState = .pending
            try await collection.create(on: app.db)
            try await collection.$wallpapers.attach(wall, on: app.db)
            let id = try collection.requireID()
            let entered = CatalogTestSignal(), release = CatalogTestSignal()
            app.databases.middleware.use(PauseCatalogApproval(id: id, entered: entered, release: release))
            let approval = Task {
                try await app.testing().test(.POST, "v1/collections/\(id)/approve", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: modToken)
                }, afterResponse: { #expect($0.status == .ok) })
            }
            try #require(await entered.wait())
            let edit = Task {
                try await app.testing().test(.PUT, "v1/collections/\(id)", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: ownerToken)
                    $0.headers.contentType = .json
                    $0.body = ByteBuffer(string: """
                        {"name":"Stale edit","isExclusive":false,"artists":[],"isApproved":false,
                         "shouldSendPublicationNotification":false}
                        """)
                }, afterResponse: { #expect($0.status == .conflict) })
            }
            try #require(try await waitForCatalogLockWaiters(1, on: app.db))
            await release.open()
            _ = try await approval.value
            _ = try await edit.value
            let saved = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(saved.isApproved && saved.shouldSendPublicationNotification)
            #expect(saved.name == "Under review")
            app.databases.middleware.clear()
            try await app.autoRevert()
        } catch {
            app.databases.middleware.clear()
            try? await app.autoRevert()
            try await app.asyncShutdown()
            try await eventLoops.shutdownGracefully()
            throw error
        }
        try await app.asyncShutdown()
        try await eventLoops.shutdownGracefully()
    }

    @Test("Approval and artwork edits preserve review state without blocking unrelated collections")
    func approvalAndArtworkEdit() async throws {
        // Keep enough connections for three concurrent requests instead of sizing this fixture from the runner CPU count.
        let eventLoops = MultiThreadedEventLoopGroup(numberOfThreads: 4)
        _ = try requireTestDatabaseURL()
        let app = try await makeTestApplication(eventLoopGroupProvider: .shared(eventLoops))
        do {
            try await configure(app)
            let owner = User(clerkID: "concurrency_owner", name: "Owner",
                             imageURL: URL(string: "https://example.com/owner.png")!, color: "blue")
            let moderator = User(clerkID: "concurrency_moderator", name: "Moderator",
                                 imageURL: URL(string: "https://example.com/moderator.png")!, color: "blue")
            moderator.accessRole = .moderator
            let otherOwner = User(clerkID: "concurrency_other", name: "Other",
                                  imageURL: URL(string: "https://example.com/other.png")!, color: "blue")
            for (user, token) in [(owner, "sk_concurrent_owner"), (moderator, "sk_concurrent_moderator"),
                                  (otherOwner, "sk_concurrent_other")] {
                user.isTeamMember = true
                try await user.create(on: app.db)
                let key = try User.AccessKey(name: "Concurrency test", key: token)
                key.$user.id = try user.requireID()
                try await key.create(on: app.db)
            }
            let wall = Wallpaper(lastUpdateDate: .now, name: "Reviewed artwork",
                                 imageURL: URL(string: "https://example.com/art.png")!,
                                 proxyImageURL: URL(string: "https://example.com/thumb.png")!,
                                 aiUse: "none", tags: [], keywords: [])
            wall.ownerID = try owner.requireID()
            try await wall.create(on: app.db)
            try await wall.$artists.attach(owner, on: app.db)
            let collection = WallpaperCollection(lastUpdateDate: .now, name: "Under review",
                                                 isExclusive: false, aiUse: "none", tags: [])
            collection.ownerID = try owner.requireID()
            collection.reviewState = .pending
            try await collection.create(on: app.db)
            try await collection.$wallpapers.attach(wall, on: app.db)
            let unrelated = WallpaperCollection(lastUpdateDate: .now, name: "Unrelated",
                                                isExclusive: false, aiUse: "none", tags: [])
            unrelated.ownerID = try otherOwner.requireID()
            try await unrelated.create(on: app.db)
            let collectionID = try collection.requireID()
            let wallpaperID = try wall.requireID()
            let unrelatedID = try unrelated.requireID()
            let entered = CatalogTestSignal()
            let release = CatalogTestSignal()
            app.databases.middleware.use(PauseCatalogApproval(id: collectionID, entered: entered, release: release))

            let approval = Task {
                try await app.testing().test(.POST, "v1/collections/\(collectionID)/approve", beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: "sk_concurrent_moderator")
                }, afterResponse: { res in #expect(res.status == .ok) })
            }
            try #require(await entered.wait(), "Approval must reach its save before concurrent requests start")
            let edit = Task {
                try await app.testing().test(.PUT, "v1/wallpapers/url/\(wallpaperID)", beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: "sk_concurrent_owner")
                    try req.content.encode(WallpaperUpdateWithURLDTOV1(name: "Unreviewed revision"))
                }, afterResponse: { res in #expect(res.status == .ok) })
            }
            // This request must complete while approval still holds its transaction open.
            // A catalog-wide lock would block it until the bounded approval gate expires.
            try await app.testing().test(.PUT, "v1/collections/\(unrelatedID)", beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: "sk_concurrent_other")
                try req.content.encode(WallpaperCollectionDTOV1(
                    id: nil, lastUpdateDate: nil, name: "Independent edit", isExclusive: false,
                    artists: [], aiUse: nil, tags: nil, wallpapers: nil, isApproved: false
                ))
            }, afterResponse: { res in #expect(res.status == .ok) })
            await release.open()
            _ = try await approval.value
            _ = try await edit.value
            let updated = try #require(try await WallpaperCollection.find(collectionID, on: app.db))
            #expect(updated.isApproved == false)
            #expect(updated.reviewState == .pending)
            #expect(try await Wallpaper.find(wallpaperID, on: app.db)?.name == "Unreviewed revision")
            #expect(try await WallpaperCollection.find(unrelatedID, on: app.db)?.name == "Independent edit")
            app.databases.middleware.clear()
            try await app.autoRevert()
        } catch {
            app.databases.middleware.clear()
            try? await app.autoRevert()
            try await app.asyncShutdown()
            try await eventLoops.shutdownGracefully()
            throw error
        }
        try await app.asyncShutdown()
        try await eventLoops.shutdownGracefully()
    }
}

private struct PauseCatalogApproval: AsyncModelMiddleware {
    let id: UUID
    let entered: CatalogTestSignal
    let release: CatalogTestSignal

    func update(model: WallpaperCollection, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        if model.id == id, model.isApproved {
            await entered.open()
            guard await release.wait() else {
                Issue.record("Unrelated collection edit was blocked by approval")
                throw Abort(.requestTimeout)
            }
        }
        try await next.update(model, on: db)
    }
}

/// A one-shot test gate with a deadline so failed locking assertions cannot hang the suite.
private actor CatalogTestSignal {
    private var opened = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func open() {
        opened = true
        for waiter in waiters.values { waiter.resume(returning: true) }
        waiters.removeAll()
    }

    func wait() async -> Bool {
        if opened { return true }
        let id = UUID()
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            expire(id)
        }
        defer { deadline.cancel() }
        return await withCheckedContinuation { waiters[id] = $0 }
    }

    private func expire(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(returning: false)
    }
}


extension V1CatalogConcurrencyTests {
    @Test("Wallpaper edits and collection deletion use the same lock order across different users")
    func opposingMutationOrder() async throws {
        let eventLoops = MultiThreadedEventLoopGroup(numberOfThreads: 4)
        _ = try requireTestDatabaseURL()
        let app = try await makeTestApplication(eventLoopGroupProvider: .shared(eventLoops))
        do {
            try await configure(app)
            // The blocker, two HTTP mutations, and lock observer must not contend for a single pool slot.
            try app.databases.use(.postgres(url: requireTestDatabaseURL(), maxConnectionsPerEventLoop: 4), as: .psql)
            app.databases.reinitialize(.psql)
            let owner = User(clerkID: "lock_owner", name: "Owner", imageURL: URL(string: "https://example.com/owner")!, color: "blue")
            let moderator = User(clerkID: "lock_moderator", name: "Moderator", imageURL: URL(string: "https://example.com/mod")!, color: "blue")
            moderator.accessRole = .moderator
            for (user, token) in [(owner, "sk_order_owner"), (moderator, "sk_order_moderator")] {
                user.isTeamMember = true
                try await user.create(on: app.db)
                let key = try User.AccessKey(name: "Lock order", key: token)
                key.$user.id = try user.requireID()
                try await key.create(on: app.db)
            }
            let wall = Wallpaper(lastUpdateDate: .now, name: "Original", imageURL: URL(string: "https://example.com/image")!,
                                 proxyImageURL: URL(string: "https://example.com/thumb")!, aiUse: "none", tags: [], keywords: [])
            wall.ownerID = try owner.requireID()
            try await wall.create(on: app.db)
            try await wall.$artists.attach(owner, on: app.db)
            let collection = WallpaperCollection(lastUpdateDate: .now, name: "Collection", isExclusive: false, aiUse: "none", tags: [])
            collection.ownerID = try owner.requireID()
            try await collection.create(on: app.db)
            try await collection.$wallpapers.attach(wall, on: app.db)
            let wallID = try wall.requireID()
            let collectionID = try collection.requireID()
            let entered = CatalogTestSignal()
            let release = CatalogTestSignal()
            // Hold the wallpaper so both real routes enter their competing lock paths.
            let blocker = Task {
                try await app.db.transaction { db in
                    try await DatabaseRows.lock(Wallpaper.self, id: wallID, on: db)
                    await entered.open()
                    guard await release.wait() else { throw Abort(.requestTimeout) }
                }
            }
            try #require(await entered.wait())
            let edit = Task {
                try await app.testing().sendRequest(.PUT, "v1/wallpapers/url/\(wallID)", beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: "sk_order_moderator")
                    try req.content.encode(WallpaperUpdateWithURLDTOV1(name: "Concurrent edit"))
                })
            }
            try #require(try await waitForCatalogLockWaiters(1, on: app.db))
            let deletion = Task {
                try await app.testing().sendRequest(.DELETE, "v1/collections/\(collectionID)", beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: "sk_order_owner")
                })
            }
            try #require(try await waitForCatalogLockWaiters(2, on: app.db))
            await release.open()
            try await blocker.value
            #expect(try await edit.value.status == .ok)
            #expect(try await deletion.value.status == .noContent)
            #expect(try await Wallpaper.find(wallID, on: app.db)?.name == "Concurrent edit")
            #expect(try await WallpaperCollection.find(collectionID, on: app.db) == nil)

            // Discover the old membership, then attach an additional collection while the edit waits.
            let first = WallpaperCollection(lastUpdateDate: .now, name: "First", isExclusive: false, aiUse: "none", tags: [])
            let added = WallpaperCollection(lastUpdateDate: .now, name: "Added", isExclusive: false, aiUse: "none", tags: [])
            for item in [first, added] {
                item.ownerID = try owner.requireID()
                try await item.create(on: app.db)
            }
            try await first.$wallpapers.attach(wall, on: app.db)
            let attached = CatalogTestSignal()
            let attach = CatalogTestSignal()
            let membershipChange = Task {
                try await app.db.transaction { db in
                    try await DatabaseRows.lock(WallpaperCollection.self, ids: [first.requireID(), added.requireID()], on: db)
                    await attached.open()
                    guard await attach.wait() else { throw Abort(.requestTimeout) }
                    try await DatabaseRows.lock(Wallpaper.self, id: wallID, on: db)
                    try await added.$wallpapers.attach(wall, on: db)
                }
            }
            try #require(await attached.wait())
            let staleEdit = Task {
                try await app.testing().sendRequest(.PUT, "v1/wallpapers/url/\(wallID)", beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: "sk_order_moderator")
                    try req.content.encode(WallpaperUpdateWithURLDTOV1(name: "Must not commit"))
                })
            }
            try #require(try await waitForCatalogLockWaiters(1, on: app.db))
            await attach.open()
            try await membershipChange.value
            #expect(try await staleEdit.value.status == .conflict)
            #expect(try await Wallpaper.find(wallID, on: app.db)?.name == "Concurrent edit")
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            try await eventLoops.shutdownGracefully()
            throw error
        }
        try await app.asyncShutdown()
        try await eventLoops.shutdownGracefully()
    }
}

/// Observes actual PostgreSQL lock waits so the regression does not depend on request timing.
private func waitForCatalogLockWaiters(_ count: Int, on db: any Database) async throws -> Bool {
    let sql = try #require(db as? any SQLDatabase)
    for _ in 0..<100 {
        let row = try #require(try await sql.raw("SELECT count(*) AS count FROM pg_stat_activity WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0").first())
        if try row.decode(column: "count", as: Int.self) >= count { return true }
        try await Task.sleep(for: .milliseconds(50))
    }
    return false
}
