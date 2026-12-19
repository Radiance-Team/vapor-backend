import Fluent
import Vapor

/// Registers public, authenticated, and administrator-impersonated API routes.
///
/// - Parameter app: The configured application to receive the routes.
/// - Throws: A route-registration error.
/// - Note: The root redirect and build version endpoints are outside `/v1`.
func routes(_ app: Application) throws {
    let commitHash = "%%REPLACE_HERE_IN_CI%%"
    app.middleware.use(DatabaseConflictMiddleware())
    app.middleware.use(DatabaseReadCacheInvalidationMiddleware(cache: app.publicDatabaseReadCache))
    app.get { req async throws in
        req.redirect(to: "https://radiancewallpapers.com", redirectType: .permanent)
    }

    app.get("version") { _ async -> String in
        "Running commit: \(commitHash)"
    }
    app.get("version.json") { _ async -> [String: String] in
        ["commit_hash": commitHash]
    }
    
    let api = app.grouped("v1")
    try registerUserRoutes(api)
    try api.register(collection: CatalogImportController())

    // After administrator verification, resolve the acting profile by Clerk subject.
    let impersonated = api.grouped("admin", ":impersonatedUserID").grouped(Authenticator(), User.guardMiddleware())
    try registerUserRoutes(impersonated)

    // A backend UUID also lets administrators act as profiles without a Clerk link.
    let imported = api.grouped("admin", "by-id", ":impersonatedBackendUserID")
        .grouped(Authenticator(), User.guardMiddleware())
    try registerUserRoutes(imported)
}

private func registerUserRoutes(_ routes: any RoutesBuilder) throws {
    try routes.register(collection: WallpaperCollectionsController())
    try routes.register(collection: WallpaperController())
    try routes.register(collection: UserController())
    try routes.register(collection: UserClerkLinkController())
    try routes.register(collection: UserLegacyIDController())
    try routes.register(collection: CollaborationController())
    try routes.register(collection: OwnershipRecoveryController())
    try routes.register(collection: OGGenerationController())
}
