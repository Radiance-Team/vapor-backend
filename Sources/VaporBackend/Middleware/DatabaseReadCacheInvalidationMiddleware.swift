import Fluent
import Vapor

/// Bypasses and invalidates the public read cache for the duration of a write request.
struct DatabaseReadCacheInvalidationMiddleware: AsyncMiddleware {
    let cache: PublicDatabaseReadCache

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        switch request.method {
        case .POST, .PUT, .PATCH, .DELETE:
            return try await cache.withWrite { try await next.respond(to: request) }
        default:
            return try await next.respond(to: request)
        }
    }
}

/// Bypasses and invalidates the public read cache around writes to the registered model.
///
/// - Important: An enclosing transaction needs its own cache scope through commit.
struct DatabaseReadCacheModelMiddleware<ModelType: Model>: AsyncModelMiddleware {
    typealias Model = ModelType
    let cache: PublicDatabaseReadCache

    func create(model: ModelType, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        try await cache.withWrite { try await next.create(model, on: db) }
    }

    func update(model: ModelType, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        try await cache.withWrite { try await next.update(model, on: db) }
    }

    func delete(model: ModelType, force: Bool, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        try await cache.withWrite { try await next.delete(model, force: force, on: db) }
    }

    func softDelete(model: ModelType, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        try await cache.withWrite { try await next.softDelete(model, on: db) }
    }

    func restore(model: ModelType, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        try await cache.withWrite { try await next.restore(model, on: db) }
    }
}
