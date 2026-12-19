@testable import VaporBackend
import Fluent
import FluentSQL
import Foundation
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Discord publication notifications", .serialized)
struct V1DiscordPublicationNotificationTests {
    private let fixture = ImportedUserFixture()
    private let webhookURL = "https://discord.com/api/webhooks/publications/token?thread_id=123&wait=false"

    @Test("Moderator approval announces once with artist credit and an optional ping",
          arguments: [nil, "{}", "{\"ping\":null}", "{\"ping\":true}", "{\"ping\":false}"] as [String?])
    func approval(body: String?) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (admin, adminToken) = try await fixture.admin(app)
            admin.name = "Moderator"
            try await admin.save(on: app.db)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            #expect(await recorder.requests.isEmpty)
            try await action("approve", id: id, token: token, body: body, expected: .forbidden, on: app)
            try await action("approve", id: id, token: adminToken, body: body, on: app)
            #expect(await recorder.requests.isEmpty)
            try await runQueuedJobs(app)
            try await action("approve", id: id, token: adminToken, expected: .conflict, on: app)
            try await runQueuedJobs(app)
            let requests = await recorder.requests
            #expect(requests.count == 1)
            let request = try #require(requests.first)
            #expect(request.method == .POST)
            #expect(request.timeout == .seconds(5))
            #expect(request.headers.contentType == .json)
            let query = try #require(URLComponents(string: request.url.string)?.queryItems)
            #expect(query.contains(URLQueryItem(name: "thread_id", value: "123")))
            #expect(query.filter { $0.name == "wait" } == [URLQueryItem(name: "wait", value: "true")])
            let json = try object(request)
            let mention = body == "{\"ping\":false}" ? "" : "<@&1396920489133215845>\n"
            #expect(json["content"] as? String == mention + """
                Test collection **<:Radiance_app:1473902560984436756> Radiance Original**
                by Imported artist

                Collection description

                https://app.radiancewallpapers.com/collection?collectionId=\(id.uuidString.lowercased())
                """)
            let mentions = try #require(json["allowed_mentions"] as? [String: Any])
            #expect(mentions["parse"] as? [String] == [])
            #expect(mentions["roles"] as? [String] == ["1396920489133215845"])
            #expect(mentions["users"] == nil)
            #expect(json["flags"] == nil)
            #expect(json["embeds"] == nil)
            #expect(json["components"] == nil)
        }
    }

    @Test("Only verified nonempty creations announce publication", arguments: [false, true])
    func creation(verified: Bool) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: verified, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.count == (verified ? 1 : 0))
        }
    }

    @Test("Verified draft and rejected submissions announce publication", arguments: [false, true])
    func submission(verified: Bool) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: verified, on: app)
            let id = UUID()
            app.discordModerationWebhookURL = nil
            app.discordPublicationWebhookURL = nil
            try await create(id: id, wall: wall, token: token, on: app)
            let recorder = install(on: app, collectionID: id)
            for state in [CollectionReviewState.draft, .rejected] {
                let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
                collection.isApproved = false
                collection.reviewState = state
                try await collection.save(on: app.db)
                try await action("submit", id: id, token: token, on: app)
                try await action("submit", id: id, token: token, expected: .conflict, on: app)
                try await runQueuedJobs(app)
                #expect(await recorder.requests.count == (verified ? 1 : 0))
            }
        }
    }

    @Test("An opted-out collection stays silent when approved or republished")
    func optedOut() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            try await app.testing().test(.PUT, "v1/collections/\(id)", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminToken)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: """
                    {"name":"Test collection","isExclusive":true,"artists":[],"shouldSendPublicationNotification":false}
                    """)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(WallpaperCollectionDTOV1.self).shouldSendPublicationNotification == false)
            })
            try await app.testing().test(.GET, "v1/collections/queue", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminToken)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode([WallpaperCollectionDTOV1].self).first?.shouldSendPublicationNotification == false)
            })
            try await action("approve", id: id, token: adminToken, on: app)
            #expect(try await DiscordPublicationNotifier.claimNotification(for: id, on: app.db) == false)
            try await app.testing().test(.POST, "v1/collections/\(id)/reject", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminToken)
                try $0.content.encode(CollectionRejectionDTOV1(reason: "Needs a correction"))
            }, afterResponse: { response in #expect(response.status == .noContent) })
            try await action("submit", id: id, token: token, on: app)
            try await action("approve", id: id, token: adminToken, on: app)
            try await runQueuedJobs(app)
            #expect(try await DiscordPublicationNotifier.claimNotification(for: id, on: app.db) == false)
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("Verified artists use the saved preference for creation and submission", arguments: [false, true])
    func verifiedOptOut(onSubmit: Bool) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: true, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: onSubmit ? nil : wall, token: token,
                             preference: onSubmit ? nil : false, on: app)
            if onSubmit {
                let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
                try await collection.$wallpapers.attach(wall, on: app.db)
                try await app.testing().test(.PUT, "v1/collections/\(id)", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    $0.headers.contentType = .json
                    $0.body = ByteBuffer(string: """
                    {"name":"Test collection","isExclusive":true,"artists":[],"shouldSendPublicationNotification":false}
                    """)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(WallpaperCollectionDTOV1.self).shouldSendPublicationNotification == false)
                })
                try await action("submit", id: id, token: token, on: app)
            }
            try await runQueuedJobs(app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == true)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.shouldSendPublicationNotification == false)
            #expect(try await DiscordPublicationNotifier.claimNotification(for: id, on: app.db) == false)
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("Concurrent notification claims succeed once without changing catalog timestamps")
    func concurrentClaims() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: true, on: app)
            let id = UUID()
            app.discordModerationWebhookURL = nil
            app.discordPublicationWebhookURL = nil
            try await create(id: id, wall: wall, token: token, on: app)
            let before = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(before.shouldSendPublicationNotification)
            let claims = try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<8 {
                    group.addTask { try await DiscordPublicationNotifier.claimNotification(for: id, on: app.db) }
                }
                var count = 0
                for try await claimed in group where claimed { count += 1 }
                return count
            }
            #expect(claims == 1)
            let after = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(after.shouldSendPublicationNotification == false)
            #expect(after.lastUpdateDate == before.lastUpdateDate)
        }
    }

    @Test("Empty drafts and rolled back creations send nothing")
    func unpublishedCreation() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: true, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, duplicate: true, expected: .badRequest, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db) == nil)
            try await create(id: id, wall: nil, token: token, on: app)
            try await action("submit", id: id, token: token, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.reviewState == .draft)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("Approval failure leaves publication uncommitted and sends nothing")
    func failedApproval() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            collection.ownerID = nil
            try await collection.save(on: app.db)
            try await action("approve", id: id, token: adminToken, expected: .conflict, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == false)
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("Missing, blank, and invalid configuration disable publication notifications",
          arguments: [nil, "", "  \n", "not a URL", "http://discord.com/api/webhooks/test/token"] as [String?])
    func disabledConfiguration(url: String?) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: true, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            app.discordPublicationWebhookURL = url
            try await create(id: id, wall: wall, token: token, on: app)
            try await runQueuedJobs(app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == true)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.shouldSendPublicationNotification == true)
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("Moderator edits to a published collection do not repeat its announcement")
    func publishedEdit() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: true, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.count == 1)
            try await app.testing().test(.PUT, "v1/collections/\(id)", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminToken)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: "{\"name\":\"Updated title\",\"isExclusive\":false,\"artists\":[]}")
            }, afterResponse: { response in #expect(response.status == .ok) })
            try await runQueuedJobs(app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == true)
            #expect(await recorder.requests.count == 1)
        }
    }

    @Test("Nonexclusive announcements omit the badge and empty descriptions; credit is stable",
          arguments: [nil, " \n "] as [String?])
    func ordinaryPayload(description: String?) throws {
        let payload = try #require(DiscordPublicationNotifier.payload(collection(
            exclusive: false, description: description, artists: ["Zoe", "Amy"]
        )))
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        let mentions = try #require(json["allowed_mentions"] as? [String: Any])
        #expect(mentions["parse"] as? [String] == [])
        #expect(mentions["roles"] as? [String] == ["1396920489133215845"])
        #expect(mentions["users"] == nil)
        #expect(payload.content == """
            <@&1396920489133215845>
            Collection
            by Amy and Zoe

            https://app.radiancewallpapers.com/collection?collectionId=11111111-aaaa-bbbb-cccc-222222222222
            """)
    }

    @Test("Artist lists separate names with commas and place and before the last artist")
    func artistCredits() throws {
        let examples: [([String], String)] = [
            ([], "Unknown artist"),
            (["Amy"], "Amy"),
            (["Zoe", "Amy"], "Amy and Zoe"),
            (["Zoe", "Amy", "Ben"], "Amy, Ben, and Zoe"),
            (["Zoe", "Amy", "Ben", "Chris"], "Amy, Ben, Chris, and Zoe")
        ]
        for (artists, expected) in examples {
            let payload = try #require(DiscordPublicationNotifier.payload(collection(
                exclusive: false, description: nil, artists: artists
            )))
            #expect(payload.content.contains("\nby " + expected + "\n\n"))
        }
    }

    @Test("Large Unicode metadata preserves the required announcement fields and content limit")
    func payloadLimits() throws {
        let text = String(repeating: "👩🏽‍💻", count: 4000)
        let dto = collection(name: text, exclusive: true, description: text, artists: [text])
        let payload = try #require(DiscordPublicationNotifier.payload(dto))
        #expect(payload.content.utf16.count <= 2000)
        #expect(!payload.content.contains("\u{FFFD}"))
        #expect(payload.content.hasPrefix("<@&1396920489133215845>\n"))
        #expect(payload.content.contains(" **<:Radiance_app:1473902560984436756> Radiance Original**\nby "))
        #expect(payload.content.hasSuffix(
            "\n\nhttps://app.radiancewallpapers.com/collection?collectionId=11111111-aaaa-bbbb-cccc-222222222222"))
    }

    private func collection(name: String = "Collection", exclusive: Bool, description: String?,
                            artists: [String]) -> WallpaperCollectionDTOV1 {
        let users = artists.map {
            User(id: UUID(), name: $0, imageURL: URL(string: "https://example.com/artist.png")!, color: "blue")
                .toPublicDTO()
        }
        return WallpaperCollectionDTOV1(
            id: UUID(uuidString: "11111111-AAAA-BBBB-CCCC-222222222222"), lastUpdateDate: nil,
            name: name, isExclusive: exclusive, artists: users, aiUse: nil, tags: nil,
            wallpapers: nil, isApproved: true, description: description
        )
    }

    private func install(on app: Application, collectionID: UUID, failure: Int = 0) -> PublicationWebhookRecorder {
        let recorder = PublicationWebhookRecorder()
        app.discordModerationWebhookURL = nil
        app.discordPublicationWebhookURL = webhookURL
        app.clients.use { app in
            TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                // A separate connection must see publication before any external side effect.
                let committed = try await WallpaperCollection.find(collectionID, on: app.db)
                #expect(committed?.isApproved == true)
                #expect(committed?.reviewState == .approved)
                #expect(committed?.shouldSendPublicationNotification == false)
                await recorder.record(request)
                if failure == 1 { throw Abort(.badGateway, reason: "Test transport failure") }
                return ClientResponse(status: failure == 2 ? .tooManyRequests : .ok)
            }
        }
        return recorder
    }

    private func artist(verified: Bool, on app: Application) async throws -> (User, String, Wallpaper) {
        let owner = try await fixture.imported(app, clerkID: "publication_artist_\(UUID())")
        owner.isVerifiedArtist = verified
        try await owner.save(on: app.db)
        let token = try await fixture.key(for: owner, on: app)
        return (owner, token, try await wallpaper(owner: owner, on: app))
    }

    private func wallpaper(owner: User, on app: Application) async throws -> Wallpaper {
        let wall = Wallpaper(lastUpdateDate: .now, name: "Wallpaper", imageURL: URL(string: "https://example.com/a.png")!,
                             proxyImageURL: URL(string: "https://example.com/b.png")!, aiUse: "none", tags: [], keywords: [])
        wall.ownerID = try owner.requireID()
        try await wall.create(on: app.db)
        try await wall.$artists.attach(owner, on: app.db)
        return wall
    }

    private func create(id: UUID, wall: Wallpaper?, token: String, duplicate: Bool = false, preference: Bool? = nil,
                        expected: HTTPStatus = .ok, on app: Application) async throws {
        let member = try wall.map { "{\"id\":\"\(try $0.requireID())\"}" } ?? ""
        let setting = preference.map { ",\"shouldSendPublicationNotification\":\($0)" } ?? ""
        try await app.testing().test(.POST, "v1/collections", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            $0.headers.contentType = .json
            $0.body = ByteBuffer(string: """
                {"id":"\(id)","name":"Test collection","description":"Collection description",
                 "isExclusive":true,"artists":[],"wallpapers":[\(duplicate ? member + "," + member : member)]\(setting)}
                """)
        }, afterResponse: { response in #expect(response.status == expected) })
    }

    private func action(_ action: String, id: UUID, token: String, body: String? = nil, expected: HTTPStatus = .ok,
                        on app: Application) async throws {
        try await app.testing().test(.POST, "v1/collections/\(id)/\(action)", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            if let body {
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: body)
            }
        }, afterResponse: { response in #expect(response.status == expected) })
    }

    private func runQueuedJobs(_ app: Application) async throws {
        try await app.queues.queue.worker.run()
    }

    private func expireLeasesAndRequeue(_ app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw("UPDATE _jobs_meta SET updated_at = now() - interval '1 hour'").run()
        return try await PublicationAnnouncements.requeueInterrupted(on: app.db)
    }

    private func jobs(_ app: Application) async throws -> [(state: String, attempts: Int)] {
        let sql = try #require(app.db as? any SQLDatabase)
        return try await sql.raw("SELECT state, attempts FROM _jobs_meta").all().map {
            (try $0.decode(column: "state", as: String.self), try $0.decode(column: "attempts", as: Int.self))
        }
    }

    private func object(_ request: ClientRequest) throws -> [String: Any] {
        let body = try #require(request.body)
        return try #require(JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any])
    }
}

extension V1DiscordPublicationNotificationTests {
    @Test("Publication returns before its queued announcement, and provider failures do not repeat it",
          arguments: [0, 1, 2])
    func queuedDelivery(failure: Int) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id, failure: failure)
            try await create(id: id, wall: wall, token: token, on: app)
            try await action("approve", id: id, token: adminToken, on: app)
            #expect(await recorder.requests.isEmpty)
            #expect(try await jobs(app).map(\.state) == ["pending"])
            try await runQueuedJobs(app)
            #expect(await recorder.requests.count == 1)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.count == 1)
        }
    }

    @Test("An announcement interrupted by a restart is delivered once after its job is requeued")
    func interruptedDelivery() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            try await action("approve", id: id, token: adminToken, on: app)
            #expect(try await app.queues.queue.pop().get() != nil)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.isEmpty)
            #expect(try await expireLeasesAndRequeue(app) == 1)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.count == 1)
            #expect(try await expireLeasesAndRequeue(app) == 0)
        }
    }

    @Test("A job that keeps stopping the server is requeued at most three times")
    func repeatedInterruptions() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            try await action("approve", id: id, token: adminToken, on: app)
            for _ in 1...PublicationAnnouncements.maxRestarts {
                #expect(try await app.queues.queue.pop().get() != nil)
                #expect(try await expireLeasesAndRequeue(app) == 1)
            }
            #expect(try await app.queues.queue.pop().get() != nil)
            #expect(try await expireLeasesAndRequeue(app) == 0)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("A job another server is still running keeps its lease and is not requeued")
    func activeLease() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            _ = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            try await action("approve", id: id, token: adminToken, on: app)
            #expect(try await app.queues.queue.pop().get() != nil)
            #expect(try await PublicationAnnouncements.requeueInterrupted(on: app.db) == 0)
            #expect(try await jobs(app).map(\.state) == ["processing"])
        }
    }

    @Test("A job that fails before announcing is retried later instead of being dropped")
    func failedJobRetries() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            try await action("approve", id: id, token: adminToken, on: app)
            let job = PublicationAnnouncementJob()
            job.stopping.withLockedValue { $0 = true }
            app.queues.add(job)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.isEmpty)
            let rows = try await jobs(app)
            #expect(rows.map(\.state) == ["pending"])
            #expect(rows.map(\.attempts) == [1])
            #expect(try await WallpaperCollection.find(id, on: app.db)?.shouldSendPublicationNotification == true)
        }
    }

    @Test("A server stopped while waiting for the engine leaves the job to the next server, which announces once")
    func stopDuringEngineWait() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            app.discordModerationWebhookURL = nil
            try await create(id: id, wall: wall, token: token, on: app)
            let recorder = PublicationWebhookRecorder()
            let gate = EngineGate()
            let engine = OGPreviewEngine(token: "test-token", engineURL: "https://engine.example.test/og")

            let stopping = try await makeTestApplication()
            try await configure(stopping)
            stopping.discordModerationWebhookURL = nil
            stopping.discordPublicationWebhookURL = webhookURL
            stopping.ogPreviewEngine = engine
            stopping.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                    await recorder.record(request)
                    guard request.url.host == "engine.example.test" else { return ClientResponse(status: .ok) }
                    await gate.wait()
                    return ClientResponse(status: .badRequest)
                }
            }
            stopping.queues.configuration.workerCount = .custom(1)
            stopping.queues.configuration.refreshInterval = .milliseconds(20)
            try stopping.queues.startInProcessJobs()

            app.discordPublicationWebhookURL = webhookURL
            app.ogPreviewEngine = engine
            try await action("approve", id: id, token: adminToken, on: app)
            for _ in 0..<250 where await recorder.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(await recorder.requests.map(\.url.host) == ["engine.example.test"])
            try await stopping.asyncShutdown()
            await gate.open()
            try await Task.sleep(for: .milliseconds(300))
            #expect(await recorder.requests.allSatisfy { $0.url.host == "engine.example.test" })
            #expect(try await WallpaperCollection.find(id, on: app.db)?.shouldSendPublicationNotification == true)
            #expect(try await jobs(app).count == 1)

            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                    await recorder.record(request)
                    guard request.url.host == "engine.example.test" else { return ClientResponse(status: .ok) }
                    var response = ClientResponse(status: .ok)
                    let batch = try request.content.decode(OGBatchRequest.self)
                    try response.content.encode(OGBatchResponse(results: batch.items.map {
                        .init(wallpaperId: $0.wallpaperId, format: $0.format, status: .rendered)
                    }))
                    return response
                }
            }
            #expect(try await PublicationAnnouncements.requeueInterrupted(on: app.db) == 0)
            #expect(try await expireLeasesAndRequeue(app) == 1)
            try await runQueuedJobs(app)
            #expect(await recorder.requests.filter { $0.url.host == "discord.com" }.count == 1)
            #expect(try await jobs(app).isEmpty)
        }
    }

    @Test("Publication announces after the cover's preview and renders the rest, and a failed cover, afterwards",
          arguments: [HTTPStatus.ok, .badRequest])
    func previewsBeforeAnnouncement(engineStatus: HTTPStatus) async throws {
        try await fixture.withApp { app in
            let (owner, token, wall) = try await artist(verified: false, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            app.discordModerationWebhookURL = nil
            try await create(id: id, wall: wall, token: token, on: app)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            for _ in 1...6 {
                try await collection.appendWallpaper(try await wallpaper(owner: owner, on: app), on: app.db)
            }
            let recorder = PublicationWebhookRecorder()
            app.discordPublicationWebhookURL = webhookURL
            app.ogPreviewEngine = OGPreviewEngine(token: "test-token", engineURL: "https://engine.example.test/og")
            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                    await recorder.record(request)
                    guard request.url.host == "engine.example.test" else { return ClientResponse(status: .ok) }
                    var response = ClientResponse(status: engineStatus)
                    if engineStatus == .ok {
                        let batch = try request.content.decode(OGBatchRequest.self)
                        try response.content.encode(OGBatchResponse(results: batch.items.map {
                            .init(wallpaperId: $0.wallpaperId, format: $0.format, status: .rendered)
                        }))
                    }
                    return response
                }
            }
            try await action("approve", id: id, token: adminToken, on: app)
            try await runQueuedJobs(app)
            let expectedCounts = engineStatus == .ok ? [1, 6] : [1, 6, 1]
            let requests = await recorder.requests
            #expect(requests.map(\.url.host) == ["engine.example.test", "discord.com"]
                + Array(repeating: "engine.example.test", count: expectedCounts.count - 1))
            let batches = try requests.filter { $0.url.host == "engine.example.test" }
                .map { try $0.content.decode(OGBatchRequest.self) }
            #expect(batches.map(\.items.count) == expectedCounts)
            #expect(batches.allSatisfy { $0.collectionId == id.uuidString })
            #expect(batches[0].items.map(\.wallpaperId) == [wall.id?.uuidString])
            #expect((batches[1].items.first?.wallpaperId == wall.id?.uuidString) == (engineStatus != .ok))
            #expect(batches.flatMap(\.items).allSatisfy { $0.format == "landscape" })
            #expect(requests[0].headers.first(name: "X-OG-Token") == "test-token")
            #expect(requests[0].timeout != nil)
        }
    }
}

private actor EngineGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private actor PublicationWebhookRecorder {
    var requests: [ClientRequest] = []
    func record(_ request: ClientRequest) { requests.append(request) }
}
