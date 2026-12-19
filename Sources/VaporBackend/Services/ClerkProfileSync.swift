import Fluent
import FluentPostgresDriver
import Vapor

/// Updates a Clerk account's avatar from a saved image reference.
protocol ClerkProfileTransport: Sendable {
    /// Sets the avatar for a Clerk account.
    ///
    /// - Parameters:
    ///   - subject: The linked Clerk account ID.
    ///   - imageURL: The current saved profile image URL.
    /// - Throws: An error when the avatar cannot be fetched or saved to Clerk.
    func update(subject: String, imageURL: URL) async throws
}

struct ClerkProfileHTTPTransport<HTTPClient: Client>: ClerkProfileTransport {
    let client: HTTPClient
    let secret: String

    struct ImagePayload: Content { let file: File }

    /// Updates a Clerk avatar using a Cloudflare-hosted image.
    ///
    /// - Parameters:
    ///   - subject: The Clerk account ID to update.
    ///   - imageURL: An HTTPS `imagedelivery.net` URL without credentials or a nonstandard port.
    /// - Throws: HTTP 400 for an unsupported URL, or HTTP 502 for invalid image data or a rejected
    ///   Clerk upload. Also propagates transport errors.
    /// - Important: Downloaded payloads over 20 MiB are rejected before avatar upload.
    ///   Download and upload each have a 15-second timeout.
    func update(subject: String, imageURL: URL) async throws {
        guard let encoded = subject.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw Abort(.badRequest)
        }
        let endpoint = "https://api.clerk.com/v1/users/" + encoded
        let headers: HTTPHeaders = ["Authorization": "Bearer " + secret]
        // Only provider-hosted profile uploads may be fetched, never arbitrary user URLs.
        guard imageURL.scheme == "https", imageURL.host == "imagedelivery.net",
              imageURL.user == nil, imageURL.password == nil,
              imageURL.port == nil || imageURL.port == 443 else { throw Abort(.badRequest) }
        let image = try await client.get(URI(string: imageURL.absoluteString), headers: ["Accept": "image/png,image/jpeg"]) {
            $0.timeout = .seconds(15)
        }
        guard image.status == .ok, let bytes = image.body, bytes.readableBytes > 0,
              bytes.readableBytes <= 20 * 1_024 * 1_024,
              let type = image.headers.contentType, type.type == "image" else { throw Abort(.badGateway) }
        let response = try await client.post(URI(string: endpoint + "/profile_image"), headers: headers) {
            $0.timeout = .seconds(15)
            try $0.content.encode(ImagePayload(file: File(data: bytes, filename: "profile." + type.subType)), as: .formData)
        }
        guard (200..<300).contains(Int(response.status.code)) else { throw Abort(.badGateway) }
    }
}

struct ClerkProfileWorker<Transport: ClerkProfileTransport>: Sendable {
    let database: any Database
    let transport: Transport

    /// Processes one due avatar update for its current saved profile.
    ///
    /// - Parameter now: The scheduling time used to select work and calculate retries.
    /// - Returns: `true` when due work was handled, including a deferred failure, or `false` when
    ///   nothing is due or the worker lock is unavailable.
    /// - Throws: A database error when the update cannot be processed.
    /// - Important: Delivery holds a database connection and user lock during network calls.
    ///   Reserve connection capacity for API requests.
    @discardableResult
    func runOnce(now: Date = .now) async throws -> Bool {
        do {
            return try await database.transaction { db in
                // Serialize workers across processes while API writes only acquire their user's row lock.
                try await DatabaseRows.lockTable(ClerkProfileUpdate.self, on: db)
                guard let candidate = try await ClerkProfileUpdate.query(on: db)
                    .filter(\.$nextAttemptAt <= now).sort(\.$nextAttemptAt).first() else { return false }
                try await DatabaseRows.lock(User.self, id: candidate.userID, on: db)
                guard let event = try await ClerkProfileUpdate.find(candidate.id, on: db),
                      let user = try await User.find(candidate.userID, on: db) else { return true }
                guard event.syncImage, let subject = user.clerkID, !subject.isEmpty else {
                    try await event.delete(on: db)
                    return true
                }
                do {
                    try await transport.update(subject: subject, imageURL: user.imageURL)
                    try await event.delete(on: db)
                } catch {
                    event.attempts = min(event.attempts + 1, 30)
                    event.nextAttemptAt = now.addingTimeInterval(min(3_600, 5 * pow(2, Double(min(event.attempts - 1, 10)))))
                    try await event.save(on: db)
                    db.logger.warning("Clerk profile update deferred; durable retry retained")
                }
                return true
            }
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "55P03" {
            return false
        }
    }
}

actor ClerkProfileSyncLifecycle<Transport: ClerkProfileTransport>: LifecycleHandler {
    private var task: Task<Void, Never>?
    let transport: Transport
    init(transport: Transport) { self.transport = transport }

    func didBootAsync(_ app: Application) async throws {
        guard task == nil else { return }
        let worker = ClerkProfileWorker(database: app.db, transport: transport)
        task = Task {
            while !Task.isCancelled {
                do {
                    let processed = try await worker.runOnce()
                    try await Task.sleep(for: processed ? .milliseconds(100) : .seconds(5))
                } catch is CancellationError {
                    break
                } catch {
                    app.logger.error("Clerk profile worker unavailable; durable updates retained")
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }

    func shutdownAsync(_ app: Application) async {
        task?.cancel()
        await task?.value
        task = nil
    }
}

enum ClerkProfileSync {
    /// Installs optional avatar synchronization for an application.
    ///
    /// - Parameter app: The application to host the background worker.
    /// - Note: Testing applications and applications without a Clerk secret do not install
    ///   the worker. Existing queued updates remain available for a later retry.
    static func configure(_ app: Application) {
        guard app.environment != .testing else { return }
        guard let secret = Environment.get("CLERK_SECRET_KEY"), !secret.isEmpty else {
            app.logger.warning("Clerk profile sync disabled: CLERK_SECRET_KEY is missing; updates remain queued")
            return
        }
        install(client: app.client, secret: secret, on: app)
    }

    private static func install(client: some Client, secret: String, on app: Application) {
        let transport = ClerkProfileHTTPTransport(client: client, secret: secret)
        app.lifecycle.use(ClerkProfileSyncLifecycle(transport: transport))
    }
}
