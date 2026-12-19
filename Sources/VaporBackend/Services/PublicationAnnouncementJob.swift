import FluentSQL
import NIOConcurrencyHelpers
import Queues
import QueuesFluentDriver
import Vapor

/// Snapshot taken at publication.
///
/// - Important: Keep decoding payloads already stored in the queue when adding fields.
struct PublicationAnnouncement: Codable, Sendable {
    let collectionID: UUID
    let wallpaperIDs: [UUID]
    let message: DiscordPublicationNotifier.Payload?
    /// Queue row ID used to renew the lease. Payloads queued before leases were introduced have no ID.
    var jobID: String?
}

struct PublicationAnnouncementJob: AsyncJob {
    /// Lookup name stored in `_jobs_meta`. Existing rows still reference this name after a rename.
    static let name = "PublicationAnnouncementJob"
    /// Set when shutdown begins. Kept here because shutdown clears the application's storage.
    let stopping = NIOLockedValueBox(false)

    func dequeue(_ context: QueueContext, _ payload: PublicationAnnouncement) async throws {
        let lease = payload.jobID.map { PublicationAnnouncements.renewLease(of: $0, on: context.application.db) }
        defer { lease?.cancel() }
        try await DiscordPublicationNotifier.announce(payload, app: context.application, logger: context.logger,
                                                      isStopping: { stopping.withLockedValue { $0 } })
    }

    func nextRetryIn(attempt: Int) -> Int {
        PublicationAnnouncements.retryDelay * attempt
    }
}

struct PublicationLeaseSweep: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        try await PublicationAnnouncements.requeueInterrupted(on: context.application.db)
    }
}

enum PublicationAnnouncementError: Error {
    case databaseWithoutSQL
    /// Signals that the job reached the shutdown check before claiming delivery.
    case serverStopping
}

enum PublicationAnnouncements: Migratable {
    static let workerCount = 2
    static let refreshInterval: TimeAmount = .seconds(5)
    /// Retries allowed after the first run, shared by execution failures and expired leases.
    static let maxRestarts = 3
    /// Seconds before a failed job runs again, multiplied by the attempt number.
    static let retryDelay = 30
    static let leaseRenewal: Duration = .seconds(30)
    /// Age at which a job without a recent lease renewal becomes eligible for recovery.
    static let leaseDuration: Duration = .seconds(120)

    static var migrations: [any Migration] {
        JobModelMigration()
    }

    /// Registers publication jobs. In `serve`, also recovers expired leases at startup and starts the workers and periodic sweep.
    static func configure(_ app: Application) async throws {
        app.queues.use(.fluent())
        let job = PublicationAnnouncementJob()
        app.queues.add(job)
        app.queues.schedule(PublicationLeaseSweep()).minutely().at(0)
        app.lifecycle.use(StopSignal(job: job))
        guard app.environment != .testing else { return }
        let command = app.environment.arguments.dropFirst().first
        guard command == nil || command == "serve" || command?.hasPrefix("-") == true else { return }
        try await requeueInterrupted(on: app.db)
        app.queues.configuration.workerCount = .custom(workerCount)
        app.queues.configuration.refreshInterval = refreshInterval
        try app.queues.startInProcessJobs()
        try app.queues.startScheduledJobs()
    }

    /// Stores the announcement in the Fluent queue.
    ///
    /// - Important: Pass the publication transaction so both writes commit together.
    static func enqueue(_ announcement: PublicationAnnouncement, on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            database.logger.error("The publication announcement cannot be queued: the database does not support SQL")
            throw PublicationAnnouncementError.databaseWithoutSQL
        }
        let id = JobIdentifier()
        var announcement = announcement
        announcement.jobID = id.string
        let payload = try PublicationAnnouncementJob.serializePayload(announcement)
        // Use the queue driver’s row format with the caller’s transaction.
        try await sql.insert(into: "_jobs_meta")
            .columns("id", "queue_name", "job_name", "queued_at", "delay_until", "state",
                     "max_retry_count", "attempts", "payload", "updated_at")
            .values(
                SQLBind(id.string),
                SQLBind(QueueName.default.string),
                SQLBind(PublicationAnnouncementJob.name),
                SQLFunction("now"),
                SQLLiteral.null,
                SQLLiteral.string("pending"),
                SQLBind(maxRestarts),
                SQLBind(0),
                SQLBind(Data(payload)),
                SQLFunction("now")
            )
            .run()
    }

    /// Periodically refreshes `updated_at` while the job row is processing. A failed refresh is retried at the next interval.
    ///
    /// - Returns: The renewal task. Cancel it when the job exits.
    static func renewLease(of jobID: String, on database: any Database) -> Task<Void, Never> {
        Task {
            guard let sql = database as? any SQLDatabase else { return }
            while true {
                do { try await Task.sleep(for: leaseRenewal) } catch { return }
                try? await sql.update("_jobs_meta")
                    .set("updated_at", to: SQLFunction("now"))
                    .where("id", .equal, jobID)
                    .where("state", .equal, SQLLiteral.string("processing"))
                    .run()
            }
        }
    }

    /// Requeues expired publication jobs that still have retries available and charges each one a retry.
    ///
    /// - Returns: The number of jobs moved back to pending.
    @discardableResult
    static func requeueInterrupted(on database: any Database) async throws -> Int {
        guard let sql = database as? any SQLDatabase else {
            database.logger.error("Interrupted publication jobs cannot be requeued: the database does not support SQL")
            throw PublicationAnnouncementError.databaseWithoutSQL
        }
        let rows = try await sql.update("_jobs_meta")
            .set("state", to: SQLLiteral.string("pending"))
            .set("attempts", to: SQLBinaryExpression(SQLColumn("attempts"), .add, SQLLiteral.numeric("1")))
            .set("updated_at", to: SQLFunction("now"))
            .where("state", .in, SQLGroupExpression([SQLLiteral.string("initial"), SQLLiteral.string("processing")]))
            .where("attempts", .lessThan, maxRestarts)
            .where("updated_at", .lessThan,
                   SQLRaw("now() - interval '\(Int(leaseDuration.components.seconds)) seconds'"))
            .where("queue_name", .equal, QueueName.default.string)
            .where("job_name", .equal, PublicationAnnouncementJob.name)
            .returning("id")
            .all()
        return rows.count
    }

    /// Tells running jobs that the server is stopping, before Queues and the database shut down.
    struct StopSignal: LifecycleHandler {
        let job: PublicationAnnouncementJob
        func shutdown(_ application: Application) { job.stopping.withLockedValue { $0 = true } }
        func shutdownAsync(_ application: Application) async { shutdown(application) }
    }
}
