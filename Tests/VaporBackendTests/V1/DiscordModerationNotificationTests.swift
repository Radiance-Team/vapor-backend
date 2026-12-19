@testable import VaporBackend
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Discord moderation notifications", .serialized)
struct V1DiscordModerationNotificationTests {
    private let fixture = ImportedUserFixture()
    private let webhookURL = "https://discord.com/api/webhooks/test/token?thread_id=123&wait=false&with_components=false"

    @Test("Creation notifies only committed pending submissions", arguments: [false, true])
    func creation(verified: Bool) async throws {
        try await fixture.withApp { app in
            let (owner, token, wall) = try await artist(verified: verified, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, on: app)
            if !verified { try await recorder.waitForRequests(1) }
            let requests = await recorder.requests
            #expect(requests.count == (verified ? 0 : 1))
            if !verified {
                let request = try #require(requests.first)
                #expect(request.method == .POST)
                #expect(request.timeout == .seconds(5))
                #expect(request.headers.contentType == .json)
                let query = try #require(URLComponents(string: request.url.string)?.queryItems)
                #expect(query.contains(URLQueryItem(name: "thread_id", value: "123")))
                #expect(query.filter { $0.name == "wait" } == [URLQueryItem(name: "wait", value: "true")])
                #expect(query.filter { $0.name == "with_components" }
                        == [URLQueryItem(name: "with_components", value: "true")])
                let json = try object(request)
                #expect(json["content"] as? String
                        == "## Test collection\nSubmitted for review by **Imported artist** · 1 wallpaper")
                #expect(json["flags"] == nil)
                let mentions = try #require(json["allowed_mentions"] as? [String: Any])
                #expect((mentions["parse"] as? [String]) == [])
                let embed = try #require((json["embeds"] as? [[String: Any]])?.first)
                let moderationURL = "https://upload.radiancewallpapers.com/admin/queue#collection-\(id.uuidString.lowercased())"
                #expect(embed["url"] as? String == moderationURL)
                #expect(embed["title"] == nil)
                #expect(embed["description"] == nil)
                #expect(embed["fields"] == nil)
                let image = try #require(embed["image"] as? [String: String])
                #expect(image["url"] == wall.proxyImageURL.absoluteString)
                let body = try #require(request.body)
                let text = String(decoding: body.readableBytesView, as: UTF8.self)
                #expect(!(json["content"] as? String ?? "").lowercased().contains(id.uuidString.lowercased()))
                #expect(!text.contains(try owner.requireID().uuidString))
                let row = try #require((json["components"] as? [[String: Any]])?.first)
                #expect(row["type"] as? Int == 1)
                let button = try #require((row["components"] as? [[String: Any]])?.first)
                #expect(button["type"] as? Int == 2)
                #expect(button["style"] as? Int == 5)
                #expect(button["url"] as? String == moderationURL)
                #expect(button["label"] as? String == "Review collection")
            }
        }
    }

    @Test("Portal uploads notify only after the complete batch is submitted", arguments: [false, true])
    func portalUpload(verified: Bool) async throws {
        try await fixture.withApp { app in
            let (owner, token, _) = try await artist(verified: verified, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: nil, token: token, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.reviewState == .draft)
            #expect(await recorder.requests.isEmpty)

            // The portal updates metadata before uploading its images one by one.
            try await app.testing().test(.PUT, "v1/collections/\(id)", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: "{\"name\":\"Test collection\",\"isExclusive\":true,\"artists\":[]}")
            }, afterResponse: { response in #expect(response.status == .ok) })
            for index in 1...6 {
                try await app.testing().test(.POST, "v1/collections/\(id)/wallpapers/url", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    try $0.content.encode(WallpaperCreateWithURLDTOV1(
                        name: "Wallpaper \(index)", imageURL: URL(string: "https://example.com/\(index).png")!,
                        proxyImageURL: URL(string: "https://example.com/\(index)-thumb.png")!,
                        aiUse: nil, tags: nil, keywords: nil, artistIDs: [try owner.requireID()]
                    ))
                }, afterResponse: { response in #expect(response.status == .ok) })
                #expect(try await WallpaperCollection.find(id, on: app.db)?.reviewState == .draft)
                #expect(await recorder.requests.isEmpty)
            }

            try await resubmit(id: id, token: token, on: app)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(collection.isApproved == verified)
            #expect(collection.reviewState == (verified ? .approved : .pending))
            #expect(try await ModerationEvent.query(on: app.db)
                .filter(\.$collectionID == id).filter(\.$action == .submitted).count() == 1)
            if !verified { try await recorder.waitForRequests(1) }
            let requests = await recorder.requests
            #expect(requests.count == (verified ? 0 : 1))
            if !verified {
                let json = try object(try #require(requests.first))
                #expect(json["content"] as? String
                        == "## Test collection\nSubmitted for review by **Imported artist** · 6 wallpapers")
                let embeds = try #require(json["embeds"] as? [[String: Any]])
                #expect(embeds.compactMap { ($0["image"] as? [String: String])?["url"] }
                        == (1...4).map { "https://example.com/\($0)-thumb.png" })
                try await resubmit(id: id, token: token, expected: .conflict, on: app)
                #expect(await recorder.requests.count == 1)
            }
        }
    }

    @Test("Submitting an empty draft keeps it out of Discord and the moderation queue")
    func emptySubmission() async throws {
        try await fixture.withApp { app in
            let (_, token, _) = try await artist(verified: false, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: nil, token: token, on: app)
            try await resubmit(id: id, token: token, on: app)
            try await resubmit(id: id, token: token, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.reviewState == .draft)
            #expect(await recorder.requests.isEmpty)
            #expect(try await ModerationEvent.query(on: app.db).filter(\.$collectionID == id).count() == 0)
            let (_, adminToken) = try await fixture.admin(app)
            try await app.testing().test(.GET, "v1/collections/queue", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminToken)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode([WallpaperCollectionDTOV1].self).isEmpty)
            })
        }
    }

    @Test("Previews keep collection order, prefer thumbnails, and cap the message at four images")
    func imagePreviews() throws {
        let user = User(id: UUID(), name: "Test artist", imageURL: URL(string: "https://example.com/artist.png")!,
                        color: "blue")
        let wallpapers = (1...6).map { index in
            previewWallpaper(image: "https://example.com/\(index).png", proxy: "https://example.com/\(index)-thumb.png")
        }
        let payload = previewPayload(wallpapers: wallpapers, user: user)
        #expect(payload.embeds.map { $0.image.url } == (1...4).map { "https://example.com/\($0)-thumb.png" })
        #expect(payload.content == "## Collection\nSubmitted for review by **Test artist** · 6 wallpapers")
        let request = try encoded(payload)
        let embeds = try #require(try object(request)["embeds"] as? [[String: Any]])
        #expect(embeds.count == 4)
        #expect(embeds.allSatisfy { $0["url"] as? String
            == "https://upload.radiancewallpapers.com/admin/queue#collection-11111111-aaaa-bbbb-cccc-222222222222" })
        #expect(embeds.allSatisfy { $0["title"] == nil && $0["description"] == nil && $0["fields"] == nil })
    }

    @Test("Previews fall back to original images and skip missing or unsupported URLs")
    func previewFallbacks() {
        let user = User(id: UUID(), name: "Test artist", imageURL: URL(string: "https://example.com/artist.png")!,
                        color: "blue")
        let wallpapers = [
            previewWallpaper(image: "https://example.com/original.png", proxy: nil),
            previewWallpaper(image: "https://example.com/fallback.png", proxy: "about:blank"),
            previewWallpaper(image: nil, proxy: "https://example.com/thumb.png"),
            previewWallpaper(image: "file:///tmp/a.png", proxy: nil),
            previewWallpaper(image: nil, proxy: nil)
        ]
        let payload = previewPayload(wallpapers: wallpapers, user: user)
        #expect(payload.embeds.map { $0.image.url } == [
            "https://example.com/original.png", "https://example.com/fallback.png", "https://example.com/thumb.png"
        ])
        let empty = previewPayload(wallpapers: [], user: user)
        #expect(empty.embeds.isEmpty)
        #expect(empty.content == "## Collection\nSubmitted for review by **Test artist** · 0 wallpapers")
    }

    @Test("Draft and rejected resubmissions notify once; conflicts and unauthorized requests do not")
    func resubmission() async throws {
        try await fixture.withApp { app in
            let (owner, token, wall) = try await artist(verified: false, on: app)
            let (_, otherToken, _) = try await artist(verified: false, on: app)
            let id = UUID()
            app.discordModerationWebhookURL = nil
            try await create(id: id, wall: wall, token: token, on: app)
            let recorder = install(on: app, collectionID: id)
            for state in [CollectionReviewState.draft, .rejected] {
                let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
                collection.reviewState = state
                try await collection.save(on: app.db)
                try await resubmit(id: id, token: otherToken, expected: .forbidden, on: app)
                try await resubmit(id: id, token: token, on: app)
                try await recorder.waitForRequests(state == .draft ? 1 : 2)
                try await resubmit(id: id, token: token, expected: .conflict, on: app)
            }
            let requests = await recorder.requests
            #expect(requests.count == 2)
            for (request, action) in zip(requests, ["Submitted", "Resubmitted"]) {
                #expect(try object(request)["content"] as? String
                        == "## Test collection\n\(action) for review by **Imported artist** · 1 wallpaper")
            }
            owner.isVerifiedArtist = true
            try await owner.save(on: app.db)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            collection.reviewState = .rejected
            try await collection.save(on: app.db)
            try await resubmit(id: id, token: token, on: app)
            #expect(await recorder.requests.count == 2)
        }
    }

    @Test("Rolled back creation never sends a notification")
    func rollback() async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            try await create(id: id, wall: wall, token: token, duplicate: true, expected: .badRequest, on: app)
            #expect(try await WallpaperCollection.find(id, on: app.db) == nil)
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("Missing or blank configuration disables notifications", arguments: [nil, "", "   "] as [String?])
    func disabled(url: String?) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id)
            app.discordModerationWebhookURL = url
            try await create(id: id, wall: wall, token: token, on: app)
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("HTTP errors and transport failures preserve successful submission", arguments: [false, true])
    func deliveryFailure(transportFailure: Bool) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let id = UUID()
            let recorder = install(on: app, collectionID: id, transportFailure: transportFailure,
                                   status: .tooManyRequests)
            try await create(id: id, wall: wall, token: token, on: app)
            try await recorder.waitForRequests(1)
            #expect(try await WallpaperCollection.find(id, on: app.db)?.reviewState == .pending)
            #expect(try await ModerationEvent.query(on: app.db).filter(\.$collectionID == id).count() == 1)
            #expect(await recorder.requests.count == 1)
        }
    }

    @Test("Creation and resubmission return while webhook delivery is blocked", arguments: [false, true])
    func nonblocking(resubmitting: Bool) async throws {
        try await fixture.withApp { app in
            let (_, token, wall) = try await artist(verified: false, on: app)
            let id = UUID()
            app.discordModerationWebhookURL = nil
            if resubmitting {
                try await create(id: id, wall: wall, token: token, on: app)
                let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
                collection.reviewState = .rejected
                try await collection.save(on: app.db)
            }
            let gate = DiscordDeliveryGate()
            let recorder = install(on: app, collectionID: id, gate: gate)
            // Release a regressed blocking implementation so the test fails instead of hanging.
            let watchdog = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await gate.release()
            }
            do {
                if resubmitting {
                    try await resubmit(id: id, token: token, on: app)
                } else {
                    try await create(id: id, wall: wall, token: token, on: app)
                }
                try await recorder.waitForRequests(1)
                #expect(await gate.isReleased == false)
                await gate.release()
                watchdog.cancel()
            } catch {
                await gate.release()
                watchdog.cancel()
                throw error
            }
        }
    }

    @Test("Large Unicode collection metadata stays within Discord's normal content limit")
    func payloadLimits() {
        let text = String(repeating: "👩🏽‍💻", count: 4000)
        let user = User(id: UUID(), name: text, imageURL: URL(string: "https://example.com/a.png")!, color: "blue")
        let collection = WallpaperCollectionDTOV1(
            id: UUID(), lastUpdateDate: nil, name: text, isExclusive: true,
            artists: [user.toPublicDTO()], aiUse: text, tags: [text],
            wallpapers: [], isApproved: false, ownerID: user.id, reviewState: .pending, description: text
        )
        let payload = DiscordModerationNotifier.payload(collection, submitter: user, resubmitted: false)
        #expect(payload.content.hasPrefix("## "))
        #expect(payload.content.utf16.count <= 2000)
        #expect(!payload.content.contains("\u{FFFD}"))
        #expect(payload.embeds.isEmpty)
    }

    private func previewWallpaper(image: String?, proxy: String?) -> WallpaperDTOV1 {
        WallpaperDTOV1(id: nil, lastUpdateDate: nil, name: "Preview", imageURL: image.flatMap(URL.init(string:)),
                     proxyImageURL: proxy.flatMap(URL.init(string:)), artists: nil, collections: nil,
                     aiUse: nil, tags: nil, keywords: nil)
    }

    private func previewPayload(wallpapers: [WallpaperDTOV1], user: User) -> DiscordModerationNotifier.Payload {
        let collection = WallpaperCollectionDTOV1(id: UUID(uuidString: "11111111-AAAA-BBBB-CCCC-222222222222"), lastUpdateDate: nil, name: "Collection", isExclusive: false,
                                               artists: [], aiUse: nil, tags: nil, wallpapers: wallpapers, isApproved: false)
        return DiscordModerationNotifier.payload(collection, submitter: user, resubmitted: false)
    }

    private func encoded(_ payload: DiscordModerationNotifier.Payload) throws -> ClientRequest {
        var request = ClientRequest(method: .POST)
        try request.content.encode(payload)
        return request
    }

    private func install(on app: Application, collectionID: UUID, transportFailure: Bool = false,
                         status: HTTPStatus = .ok, gate: DiscordDeliveryGate? = nil) -> DiscordWebhookRecorder {
        let recorder = DiscordWebhookRecorder()
        app.discordModerationWebhookURL = webhookURL
        app.clients.use { app in
            TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                // A separate connection must see the collection before any external side effect.
                let committed = try await WallpaperCollection.find(collectionID, on: app.db)
                #expect(committed?.reviewState == .pending)
                #expect(committed?.isApproved == false)
                await recorder.record(request)
                await gate?.waitForRelease()
                if transportFailure { throw Abort(.badGateway, reason: "Test transport failure") }
                return ClientResponse(status: status)
            }
        }
        return recorder
    }

    private func artist(verified: Bool, on app: Application) async throws -> (User, String, Wallpaper) {
        let owner = try await fixture.imported(app, clerkID: "discord_artist_\(UUID())")
        owner.isVerifiedArtist = verified
        try await owner.save(on: app.db)
        let token = try await fixture.key(for: owner, on: app)
        let wall = Wallpaper(lastUpdateDate: .now, name: "Wallpaper", imageURL: URL(string: "https://example.com/a.png")!,
                             proxyImageURL: URL(string: "https://example.com/b.png")!, aiUse: "none", tags: [], keywords: [])
        wall.ownerID = try owner.requireID()
        try await wall.create(on: app.db)
        try await wall.$artists.attach(owner, on: app.db)
        return (owner, token, wall)
    }

    private func create(id: UUID, wall: Wallpaper?, token: String, duplicate: Bool = false,
                        expected: HTTPStatus = .ok, on app: Application) async throws {
        let member = try wall.map { "{\"id\":\"\(try $0.requireID())\"}" } ?? ""
        try await app.testing().test(.POST, "v1/collections", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            $0.headers.contentType = .json
            $0.body = ByteBuffer(string: """
                {"id":"\(id)","name":"Test collection","description":"Collection description",
                 "isExclusive":true,"artists":[],"tags":["nature"],"aiUse":"none",
                 "wallpapers":[\(duplicate ? member + "," + member : member)]}
                """)
        }, afterResponse: { response in #expect(response.status == expected) })
    }

    private func resubmit(id: UUID, token: String, expected: HTTPStatus = .ok, on app: Application) async throws {
        try await app.testing().test(.POST, "v1/collections/\(id)/submit", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
        }, afterResponse: { response in #expect(response.status == expected) })
    }

    private func object(_ request: ClientRequest) throws -> [String: Any] {
        let body = try #require(request.body)
        return try #require(JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any])
    }
}

private actor DiscordWebhookRecorder {
    var requests: [ClientRequest] = []
    func record(_ request: ClientRequest) { requests.append(request) }

    func waitForRequests(_ count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while requests.count < count {
            guard ContinuousClock.now < deadline else { throw Abort(.requestTimeout) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor DiscordDeliveryGate {
    var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func waitForRelease() async {
        if !isReleased { await withCheckedContinuation { waiters.append($0) } }
    }

    func release() {
        isReleased = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
