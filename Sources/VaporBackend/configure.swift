import NIOSSL
import Fluent
import FluentPostgresDriver
import Leaf
import Vapor

/// Configures the application and applies database migrations before serving requests.
///
/// - Parameter app: The application to configure with environment settings, middleware,
///   routes, and optional delivery workers.
/// - Throws: A database configuration, migration, publication worker startup, or route-registration error.
/// - Important: This applies migrations to the configured database. Tests must supply a
///   disposable database before calling it.
public func configure(_ app: Application) async throws {
    app.middleware.use(DynamicCORSMiddleware(), at: .beginning)
    
    if let dbURL = Environment.get("DATABASE_URL") {
        try app.databases.use(.postgres(url: dbURL), as: .psql)
    } else {
        app.databases.use(DatabaseConfigurationFactory.postgres(configuration: .init(
            hostname: Environment.get("DATABASE_HOST") ?? "localhost",
            port: Environment.get("DATABASE_PORT").flatMap(Int.init(_:)) ?? SQLPostgresConfiguration.ianaPortNumber,
            username: Environment.get("DATABASE_USERNAME") ?? "vapor_username",
            password: Environment.get("DATABASE_PASSWORD") ?? "vapor_password",
            database: Environment.get("DATABASE_NAME") ?? "vapor_database",
            tls: .prefer(try .init(configuration: .clientDefault)))
        ), as: .psql)
    }

    app.migrations.add(WallpaperCollection.migrations)
    app.migrations.add(Wallpaper.migrations)
    app.migrations.add(User.migrations)
    app.migrations.add(UserClerkLink.migrations)
    app.migrations.add(ClerkProfileUpdate.migrations)
    app.migrations.add(User.AccessKey.migrations)
    app.migrations.add(WallpaperCollectionWallpaperPivot.migrations)
    app.migrations.add(WallpaperArtistPivot.migrations)
    
    app.migrations.add(CollaborationGrant.migrations)
    app.migrations.add(OwnershipAssignment.migrations)
    app.migrations.add(ReplicationOutbox.migrations)
    app.migrations.add(ImportRecord.migrations)
    app.migrations.add(UploadAsset.migrations)
    app.migrations.add(VisionTagBatch.migrations)
    app.migrations.add(ModerationEvent.migrations)
    app.migrations.add(PublicationAnnouncements.migrations)

    try await app.autoMigrate()
    app.publicDatabaseReadCache = PublicDatabaseReadCache()
    let readCache = app.publicDatabaseReadCache
    app.databases.middleware.use(DatabaseReadCacheModelMiddleware<User>(cache: readCache))
    app.databases.middleware.use(DatabaseReadCacheModelMiddleware<Wallpaper>(cache: readCache))
    app.databases.middleware.use(DatabaseReadCacheModelMiddleware<WallpaperCollection>(cache: readCache))
    app.databases.middleware.use(DatabaseReadCacheModelMiddleware<WallpaperArtistPivot>(cache: readCache))
    app.databases.middleware.use(DatabaseReadCacheModelMiddleware<WallpaperCollectionWallpaperPivot>(cache: readCache))
    FirebaseReplication.configure(app)
    ClerkProfileSync.configure(app)
    VisionTagging.configure(app)
    app.discordModerationWebhookURL = Environment.get("DISCORD_MODERATION_WEBHOOK_URL")
    app.discordPublicationWebhookURL = Environment.get("DISCORD_PUBLICATION_WEBHOOK_URL")
    app.ogPreviewEngine = OGPreviewEngine.fromEnvironment()
    try await PublicationAnnouncements.configure(app)

    app.views.use(.leaf)

    try routes(app)
}
