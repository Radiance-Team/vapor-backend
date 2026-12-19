import Fluent
import Vapor

/// Normalizes pagination and rejects offsets that cannot be represented.
struct PublicReadPagination: Hashable, Sendable {
    let page: Int
    let per: Int
    var request: PageRequest { .init(page: page, per: per) }

    init(_ request: PageRequest, maximumPer: Int? = nil) throws {
        page = max(request.page, 1)
        per = maximumPer.map { min(max(request.per, 1), $0) } ?? max(request.per, 1)
        let (offset, overflow) = (page - 1).multipliedReportingOverflow(by: per)
        let (_, endOverflow) = offset.addingReportingOverflow(per)
        guard !overflow && !endOverflow else { throw Abort(.badRequest, reason: "Page is too large") }
    }
}

enum PublicWallpaperPageKey: Hashable, Sendable {
    case index(PublicReadPagination)
    case search(tokens: [String], pagination: PublicReadPagination)
}

struct PublicArtistWallpaperPageKey: Hashable, Sendable {
    let artistID: UUID
    let pagination: PublicReadPagination
}

enum PublicDiscoveryKey: Hashable, Sendable {
    case sample
}

enum PublicUserPageKey: Hashable, Sendable {
    case index(PublicReadPagination)
    case team(PublicReadPagination)
}

struct PublicCollectionFilters: Hashable, Sendable {
    let tag: String?
    let artistName: String?
    let adventYear: Int?
    let sort: WallpaperCollectionQueryDTOV1.Sort

    init(_ query: WallpaperCollectionQueryDTOV1) {
        tag = query.tag?.lowercased()
        artistName = query.artistName?.lowercased()
        adventYear = query.adventYear
        sort = query.sort ?? .createdAt
    }
}

enum PublicCollectionPageKey: Hashable, Sendable {
    case index(PublicCollectionFilters, PublicReadPagination)
    case artist(UUID, PublicReadPagination)
}

/// Holds public query results for one application instance. Handlers build DTOs per request.
struct PublicDatabaseReadCache: Sendable {
    let discovery = DatabaseReadCache<PublicDiscoveryKey, PublicWallpaperResultRecords>(
        maximumEntries: 1, cost: { $0.cacheCost }
    )
    let wallpapers = DatabaseReadCache<UUID, PublicWallpaperDetailRecords>(cost: { $0.cacheCost })
    let wallpaperPages = DatabaseReadCache<PublicWallpaperPageKey, PublicWallpaperPageRecords>(cost: { $0.cacheCost })
    let artistWallpaperPages = DatabaseReadCache<PublicArtistWallpaperPageKey, PublicWallpaperSummaryPageRecords>(
        cost: { $0.cacheCost }
    )
    let collections = DatabaseReadCache<UUID, PublicCollectionDetailRecords>(cost: { $0.cacheCost })
    let collectionPages = DatabaseReadCache<PublicCollectionPageKey, PublicCollectionPageRecords>(cost: { $0.cacheCost })
    let users = DatabaseReadCache<UUID, PublicUserRecord>(cost: { $0.cacheCost })
    let userPages = DatabaseReadCache<PublicUserPageKey, Page<PublicUserRecord>>(cost: {
        $0.items.reduce(64) { $0 + $1.cacheCost }
    })

    /// Invalidates each store and bypasses cached reads while the operation runs.
    ///
    /// - Important: For a transaction, wrap the entire transaction so bypass continues through commit or rollback.
    func withWrite<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        await beginWrite()
        do {
            let value = try await operation()
            await endWrite()
            return value
        } catch {
            await endWrite()
            throw error
        }
    }

    private func beginWrite() async {
        await discovery.beginWrite()
        await wallpapers.beginWrite()
        await wallpaperPages.beginWrite()
        await artistWallpaperPages.beginWrite()
        await collections.beginWrite()
        await collectionPages.beginWrite()
        await users.beginWrite()
        await userPages.beginWrite()
    }

    private func endWrite() async {
        await discovery.endWrite()
        await wallpapers.endWrite()
        await wallpaperPages.endWrite()
        await artistWallpaperPages.endWrite()
        await collections.endWrite()
        await collectionPages.endWrite()
        await users.endWrite()
        await userPages.endWrite()
    }
}

extension Application {
    private struct PublicDatabaseReadCacheKey: StorageKey {
        typealias Value = PublicDatabaseReadCache
    }

    var publicDatabaseReadCache: PublicDatabaseReadCache {
        get {
            guard let cache = storage[PublicDatabaseReadCacheKey.self] else {
                preconditionFailure("Public database read cache must be initialized during configure")
            }
            return cache
        }
        set { storage[PublicDatabaseReadCacheKey.self] = newValue }
    }
}

extension Request {
    func publicReadPagination(maximumPer: Int? = nil) throws -> PublicReadPagination {
        try .init(query.decode(PageRequest.self), maximumPer: maximumPer ?? db.context.pageSizeLimit)
    }

    func publicReadID(_ parameter: String) throws -> UUID {
        guard let id = parameters.get(parameter, as: UUID.self) else { throw Abort(.notFound) }
        return id
    }
}
