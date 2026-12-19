@testable import VaporBackend
import Fluent
import FluentSQL
import Testing
import Vapor

@Suite("Clerk profile sync", .serialized)
struct ClerkProfileSyncTests {
    @Test("Profile pictures use the associated Clerk subject")
    func transport() async throws {
        let app = try await makeTestApplication()
        let recorder = ClerkRequestRecorder()
        let client = TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
            await recorder.record(request)
            if request.url.host == "imagedelivery.net" {
                #expect(request.headers.bearerAuthorization == nil)
                return ClientResponse(headers: ["Content-Type": "image/png"], body: ByteBuffer(bytes: [1, 2, 3]))
            }
            #expect(request.headers.bearerAuthorization?.token == "test-only")
            #expect(request.timeout == .seconds(15))
            return ClientResponse(status: .ok)
        }
        do {
            let transport = ClerkProfileHTTPTransport(client: client, secret: "test-only")
            try await transport.update(subject: "artist", imageURL: URL(string: "https://imagedelivery.net/account/image/public")!)
            let requests = await recorder.requests
            #expect(requests.count == 2)
            #expect(requests[0].method == .GET)
            #expect(requests[1].method == .POST)
            #expect(requests[1].url.string == "https://api.clerk.com/v1/users/artist/profile_image")
            let image = try requests[1].content.decode(ClerkProfileHTTPTransport<TestHTTPClient>.ImagePayload.self)
            #expect(Array(image.file.data.readableBytesView) == [1, 2, 3])
            await #expect(throws: (any Error).self) {
                try await transport.update(subject: "artist", imageURL: URL(string: "http://localhost/private")!)
            }
            #expect(await recorder.requests.count == 2)
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Updates roll back atomically, coalesce, retry current data, and disappear on deletion")
    func outbox() async throws {
        try await withBackendApp { app in
            let user = User(clerkID: "associated-subject", name: "Original", imageURL: URL(string: "https://imagedelivery.net/a/b/public")!, color: "primary")
            try await user.create(on: app.db)
            try await app.db.transaction { db in
                try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
                try await ClerkProfileUpdate.enqueue(user: user, image: false, on: db)
            }
            #expect(try await ClerkProfileUpdate.query(on: app.db).count() == 0)
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { db in
                    try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
                    try await ClerkProfileUpdate.enqueue(user: user, image: true, on: db)
                    throw Abort(.conflict)
                }
            }
            #expect(try await ClerkProfileUpdate.query(on: app.db).count() == 0)
            try await app.db.transaction { db in
                try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
                try await ClerkProfileUpdate.enqueue(user: user, image: true, on: db)
                try await ClerkProfileUpdate.enqueue(user: user, image: true, on: db)
            }
            #expect(try await ClerkProfileUpdate.query(on: app.db).count() == 1)
            let transport = RecordingClerkTransport()
            let worker = ClerkProfileWorker(database: app.db, transport: transport)
            let attemptTime = Date()
            #expect(try await worker.runOnce(now: attemptTime))
            let failed = try #require(try await ClerkProfileUpdate.query(on: app.db).first())
            #expect(failed.attempts == 1)
            #expect(abs(failed.nextAttemptAt.timeIntervalSince(attemptTime) - 5) < 0.001)
            user.imageURL = URL(string: "https://imagedelivery.net/a/latest/public")!
            try await user.save(on: app.db)
            await transport.allowSuccess()
            #expect(try await worker.runOnce(now: .now.addingTimeInterval(10)))
            #expect(try await ClerkProfileUpdate.query(on: app.db).count() == 0)
            let latest = try #require(await transport.updates.last)
            #expect(latest.subject == "associated-subject")
            #expect(latest.imageURL == user.imageURL)
            try await app.db.transaction { db in
                try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
                try await ClerkProfileUpdate.enqueue(user: user, image: true, on: db)
            }
            try await user.delete(on: app.db)
            #expect(try await ClerkProfileUpdate.query(on: app.db).count() == 0)
        }
    }

    @Test("Upgrade discards queued name edits and preserves queued pictures")
    func removeNameUpdates() async throws {
        try await withBackendApp { app in
            let migration = ClerkProfileUpdate.RemoveNameUpdates()
            try await migration.revert(on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            for image in [false, true] {
                let user = User(clerkID: "upgrade-\(image)", name: "Artist", imageURL: URL(string: "about:blank")!, color: "primary")
                try await user.create(on: app.db)
                try await sql.raw("""
                    INSERT INTO clerk_profile_updates (id, user_id, sync_name, sync_image, attempts, next_attempt_at)
                    VALUES (\(bind: UUID()), \(bind: user.requireID()), true, \(bind: image), 2, NOW())
                    """).run()
            }
            try await migration.prepare(on: app.db)
            let events = try await ClerkProfileUpdate.query(on: app.db).all()
            #expect(events.count == 1)
            #expect(events.first?.syncImage == true)
            #expect(events.first?.attempts == 2)
        }
    }

}

private actor ClerkRequestRecorder {
    var requests: [ClientRequest] = []
    func record(_ request: ClientRequest) { requests.append(request) }
}

private actor RecordingClerkTransport: ClerkProfileTransport {
    struct Update: Sendable {
        let subject: String
        let imageURL: URL
    }
    var updates: [Update] = []
    var failing = true
    func allowSuccess() { failing = false }
    func update(subject: String, imageURL: URL) async throws {
        updates.append(.init(subject: subject, imageURL: imageURL))
        if failing { throw Abort(.serviceUnavailable) }
    }
}
