@testable import VaporBackend
import Fluent
import Testing
import Vapor

/// All external requests must be handled by an explicit provider fixture.
func makeTestApplication(
    eventLoopGroupProvider: Application.EventLoopGroupProvider = .singleton
) async throws -> Application {
    var logger = Logger(label: "radiance.tests")
    logger.logLevel = Environment.get("TEST_LOG_LEVEL").flatMap(Logger.Level.init(rawValue:)) ?? .warning
    let app = try await Application.make(.testing, eventLoopGroupProvider, logger: logger)
    // Router-only tests skip database configuration, but still install cache middleware.
    app.publicDatabaseReadCache = PublicDatabaseReadCache()
    app.clients.use { app in
        TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
            Issue.record("Unexpected provider request: \(request.method) \(request.url.host ?? "unknown host")")
            throw Abort(.serviceUnavailable)
        }
    }
    return app
}

/// Database tests must use the explicit connection exported by Scripts/test-backend.sh.
/// Check before Application.make can load a developer's dotenv file.
func requireTestDatabaseURL() throws -> String {
    guard Environment.get("DATABASE_HOST") != nil,
          Environment.get("DATABASE_NAME") != nil,
          let url = Environment.get("DATABASE_URL"), !url.isEmpty else {
        throw Abort(.internalServerError, reason: "Run database suites with Scripts/test-backend.sh and a disposable database")
    }
    return url
}

/// Applies real application configuration and always tears down the disposable schema.
func withBackendApp(
    respond: (@Sendable (ClientRequest) async throws -> ClientResponse)? = nil,
    _ test: (Application) async throws -> Void
) async throws {
    _ = try requireTestDatabaseURL()
    let app = try await makeTestApplication()
    if let respond {
        app.clients.use { app in TestHTTPClient(eventLoop: app.eventLoopGroup.next(), respond: respond) }
    }
    do {
        try await configure(app)
        try await test(app)
        app.databases.middleware.clear()
        try await app.autoRevert()
    } catch {
        app.databases.middleware.clear()
        do { try await app.autoRevert() }
        catch { Issue.record("Test database teardown failed: \(error)") }
        try await app.asyncShutdown()
        throw error
    }
    try await app.asyncShutdown()
}

/// A fixture for the external HTTP boundary, shared by all provider suites.
struct TestHTTPClient: Client {
    let eventLoop: any EventLoop
    let respond: @Sendable (ClientRequest) async throws -> ClientResponse

    func delegating(to eventLoop: any EventLoop) -> any Client { Self(eventLoop: eventLoop, respond: respond) }

    func send(_ request: ClientRequest) -> EventLoopFuture<ClientResponse> {
        let promise = eventLoop.makePromise(of: ClientResponse.self)
        Task {
            do { promise.succeed(try await respond(request)) }
            catch { promise.fail(error) }
        }
        return promise.futureResult
    }
}
