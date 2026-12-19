import FluentPostgresDriver
import Vapor

/// Returns a conflict when PostgreSQL rolls back overlapping catalog mutations.
struct DatabaseConflictMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        do {
            return try await next.respond(to: request)
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "40P01" {
            throw Abort(.conflict, reason: "Your changes could not be saved. Refresh and try again")
        }
    }
}
