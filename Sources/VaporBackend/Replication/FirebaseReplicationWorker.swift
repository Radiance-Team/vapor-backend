import Fluent
import FluentPostgresDriver
import SQLKit
import Vapor

/// Delivers managed projections to a replica while preserving data outside their explicit scope.
protocol FirebaseReplicationTransport: Sendable {
    /// Applies a projection or throws so its durable event can be retried.
    ///
    /// - Parameter projection: Managed documents or explicit deletion targets with a worker-assigned generation.
    /// - Important: Implementations must not infer deletions from missing documents and must protect against stale deliveries.
    func reconcile(_ projection: FirebaseProjection) async throws
}

/// Processes due outbox events independently of API requests, retaining failed work for retry.
struct FirebaseReplicationWorker<Transport: FirebaseReplicationTransport>: Sendable {
    let database: any Database
    let transport: Transport

    /// Processes one due catalog-replication event.
    ///
    /// - Parameter now: The scheduling time used to select work and calculate retries.
    /// - Returns: `true` when an event was handled, including deferred delivery, or `false` when
    ///   replication is disabled, no event is due, or the worker lock is unavailable.
    /// - Throws: A database error when work cannot be handled.
    /// - Important: Delivery holds a database connection during network calls. Reserve pool
    ///   capacity for API requests. A handled event does not necessarily mean remote delivery succeeded.
    @discardableResult
    func runOnce(now: Date = .now) async throws -> Bool {
        guard FirebaseReplication.isEnabled else { return false }
        do {
            return try await database.transaction { transaction in
                guard let sql = transaction as? any SQLDatabase else {
                    throw Abort(.internalServerError, reason: "Replication requires PostgreSQL")
                }
                // Acquire the worker lock before the first query establishes the snapshot.
                try await DatabaseRows.beginSnapshot(on: transaction)
                try await DatabaseRows.lockTable(ReplicationOutbox.self, on: transaction)
                guard let event = try await ReplicationOutbox.query(on: transaction)
                    .filter(\.$blockedReason == nil)
                    .filter(\.$nextAttemptAt <= now)
                    .sort(\.$nextAttemptAt).sort(\.$createdAt).first() else { return false }
                do {
                    // Fresh canonical state makes duplicate, delayed, and post-crash retries safe.
                    var projection = try await FirebaseReplication.projection(for: event, on: transaction)
                    // Use PostgreSQL nextval because it is atomic and non-transactional, unlike a Fluent row counter.
                    guard let sequence = try await sql.select()
                        .column(SQLFunction("nextval", args: SQLLiteral.string("replication_delivery_sequence")), as: "generation")
                        .first() else {
                        throw Abort(.internalServerError, reason: "Missing replication sequence")
                    }
                    projection.generation = try sequence.decode(column: "generation", as: Int.self)
                    if !projection.documents.isEmpty || !projection.deletePaths.isEmpty {
                        try await transport.reconcile(projection)
                    }
                    try await event.delete(on: transaction)
                    if event.operation == .update {
                        // Remove only invalidations visible in this snapshot. Inserts committed
                        // after it remain queued and will observe the later canonical state.
                        try await ReplicationOutbox.query(on: transaction)
                            .filter(\.$kind == event.kind).filter(\.$entityID == event.entityID)
                            .filter(\.$operation == .update).delete()
                    }
                } catch {
                    event.attempts = min(event.attempts + 1, 30)
                    event.blockedReason = (error as? FirebaseReplicationBlocked)?.code
                    event.nextAttemptAt = now.addingTimeInterval(Self.retryDelay(attempt: event.attempts))
                    try await event.update(on: transaction)
                    // Never log credentials, response bodies, or user content from remote errors.
                    transaction.logger.warning("Firebase replication deferred", metadata: [
                        "event_id": .string(event.id?.uuidString ?? "unknown"),
                        "attempt": .string(String(event.attempts)),
                        "failure": .string(Self.failureCategory(error))
                    ])
                }
                return true
            }
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "55P03" {
            return false
        }
    }

    /// Reduces an error to a safe log category without credentials, response bodies, or user content.
    static func failureCategory(_ error: any Error) -> String {
        if let blocked = error as? FirebaseReplicationBlocked { return blocked.code }
        if let remote = error as? FirebaseHTTPFailure { return "remote_http_\(remote.status.code)" }
        if let local = error as? any AbortError { return "projection_\(local.status.code)" }
        return "transport_or_database"
    }
    /// Chooses a bounded retry wait for a failed replication event.
    ///
    /// - Parameter attempt: The updated failure count, using the initial delay for values below one.
    /// - Returns: A wait in seconds, starting at five seconds and capped at one hour.
    static func retryDelay(attempt: Int) -> TimeInterval {
        min(3_600, 5 * pow(2, Double(min(max(attempt - 1, 0), 10))))
    }
}

/// Owns the background worker task and coordinates application boot and shutdown.
actor FirebaseReplicationLifecycle<Transport: FirebaseReplicationTransport>: LifecycleHandler {
    private var task: Task<Void, Never>?
    let transport: Transport
    /// Creates a lifecycle handler with the transport used for every delivery attempt.
    init(transport: Transport) { self.transport = transport }
    /// Starts one polling task, pausing briefly after work and five seconds when idle or unavailable.
    func didBootAsync(_ application: Application) async throws {
        guard task == nil else { return }
        let worker = FirebaseReplicationWorker(database: application.db, transport: transport)
        task = Task {
            while !Task.isCancelled {
                do {
                    let processed = try await worker.runOnce()
                    try await Task.sleep(for: processed ? .milliseconds(100) : .seconds(5))
                } catch is CancellationError {
                    break
                } catch {
                    application.logger.error("Firebase replication worker unavailable; durable events retained")
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }
    /// Cancels polling and waits for the current worker task before releasing it.
    func shutdownAsync(_ application: Application) async {
        task?.cancel()
        await task?.value
        task = nil
    }
}

extension FirebaseReplication {
    /// Installs the optional worker when explicitly enabled outside the testing environment.
    ///
    /// - Parameter app: The application whose lifecycle and HTTP client will host delivery.
    /// - Important: Disabled replication does not read credentials or capture events. Invalid enabled configuration is logged and leaves events queued.
    static func configure(_ app: Application) {
        // No credential discovery, parsing, or transport construction while disabled.
        guard app.environment != .testing, FirebaseReplication.isEnabled else { return }
        do {
            let configuration = try FirebaseTransportConfiguration.fromEnvironment()
            app.lifecycle.use(FirebaseReplicationLifecycle(
                transport: FirestoreReplicationTransport(client: app.client, configuration: configuration)))
        } catch {
            // A broken optional adapter must never prevent the canonical API from booting.
            app.logger.error("Firebase replication configuration invalid; worker disabled, durable events retained")
        }
    }
}
