@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("Vision tagging", .serialized)
struct VisionTaggingTests {
    @Test("Batch creation sends one keyed Gemini request per image and returns the batch name")
    func batchCreation() async throws {
        try await withVisionApp { app in
            let recorder = VisionRequestRecorder()
            let transport = geminiTransport(app: app) { request in
                await recorder.record(request)
                if request.url.host == "imagedelivery.net" {
                    return ClientResponse(headers: ["Content-Type": "image/png"], body: ByteBuffer(bytes: [1, 2, 3]))
                }
                #expect(request.headers.first(name: "x-goog-api-key") == "test-only")
                return ClientResponse(headers: ["Content-Type": "application/json"], body: ByteBuffer(string: #"{"name":"batches/abc-123"}"#))
            }
            let thumbnail = try await transport.thumbnail(at: URL(string: "https://imagedelivery.net/account/image/thumbnail")!)
            #expect(thumbnail.mimeType == "image/png")
            #expect(thumbnail.data == Data([1, 2, 3]))

            let name = try await transport.submit([(key: "wallpaper-1", thumbnail: thumbnail)])
            #expect(name == "batches/abc-123")
            let requests = await recorder.requests
            #expect(requests[1].url.string
                == "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:batchGenerateContent")
            let sent = try requests[1].content.decode(GeminiVisionTransport<TestHTTPClient>.BatchCreateRequest.self)
            #expect(sent.batch.displayName == "radiance-vision-tags")
            let entries = sent.batch.inputConfig.requests.requests
            #expect(entries.map(\.metadata.key) == ["wallpaper-1"])
            let request = try #require(entries.first?.request)
            #expect(request.generationConfig.responseSchema.type == "ARRAY")
            #expect(request.generationConfig.responseSchema.items.type == "STRING")
            #expect(request.contents.first?.parts?.first?.inlineData?.mimeType == "image/png")
            #expect(request.contents.first?.parts?.first?.inlineData?.data == Data([1, 2, 3]).base64EncodedString())
            #expect(request.contents.first?.parts?.last?.text == GeminiVisionTransport<TestHTTPClient>.prompt)
        }
    }

    @Test("Only Cloudflare-hosted thumbnails are downloaded")
    func thumbnailHost() async throws {
        try await withVisionApp { app in
            let recorder = VisionRequestRecorder()
            let transport = geminiTransport(app: app) { request in
                await recorder.record(request)
                return ClientResponse(headers: ["Content-Type": "image/png"], body: ByteBuffer(bytes: [1]))
            }
            await #expect(throws: VisionTaggingError.thumbnailNotHosted) {
                try await transport.thumbnail(at: URL(string: "http://localhost/private.png")!)
            }
            #expect(await recorder.requests.isEmpty)
        }
    }

    @Test("Refused or not found batch creations and batch names outside batches/<id> are typed errors")
    func batchCreationFailures() async throws {
        try await withVisionApp { app in
            let refused = geminiTransport(app: app) { _ in ClientResponse(status: .forbidden) }
            await #expect(throws: VisionTaggingError.providerUnavailable(reason: "status 403")) {
                try await refused.submit([])
            }
            let unknownModel = geminiTransport(app: app) { _ in ClientResponse(status: .notFound) }
            await #expect(throws: VisionTaggingError.providerUnavailable(reason: "status 404")) {
                try await unknownModel.submit([])
            }
            let misnamed = geminiTransport(app: app) { _ in
                ClientResponse(headers: ["Content-Type": "application/json"], body: ByteBuffer(string: #"{"name":"models/x"}"#))
            }
            await #expect(throws: VisionTaggingError.invalidBatchName) {
                try await misnamed.submit([])
            }
        }
    }

    @Test("Batch state is read from metadata or the top level, with either Gemini prefix, and a success without answers is an error")
    func batchState() async throws {
        try await withVisionApp { app in
            func outcome(_ body: String) async throws -> VisionBatchOutcome {
                try await geminiTransport(app: app) { _ in
                    ClientResponse(headers: ["Content-Type": "application/json"], body: ByteBuffer(string: body))
                }.outcome(ofBatch: "batches/abc-123")
            }
            let cases: [(body: String, expected: VisionBatchOutcome)] = [
                (#"{"metadata":{"state":"BATCH_STATE_RUNNING"}}"#, .pending),
                (#"{"state":"JOB_STATE_PENDING"}"#, .pending),
                (#"{"metadata":{"state":"JOB_STATE_FAILED"}}"#, .failed("FAILED")),
                (#"{"state":"BATCH_STATE_EXPIRED"}"#, .failed("EXPIRED")),
            ]
            for (body, expected) in cases {
                let actual = try await outcome(body)
                #expect(actual == expected)
            }
            await #expect(throws: VisionTaggingError.noBatchAnswers) {
                try await outcome(#"{"state":"JOB_STATE_SUCCEEDED"}"#)
            }
        }
    }

    @Test("Batch answers keep their keys, and an item with an error or an unreadable answer gives no tags")
    func batchAnswers() async throws {
        try await withVisionApp { app in
            let body = #"""
            {"metadata":{"state":"BATCH_STATE_SUCCEEDED"},"response":{"inlinedResponses":{"inlinedResponses":[
              {"metadata":{"key":"a"},"response":{"candidates":[{"content":{"parts":[{"text":"[\"sky\"]"}]}}]}},
              {"metadata":{"key":"b"},"error":{"code":500,"message":"failed"}},
              {"metadata":{"key":"c"},"response":{"candidates":[{"content":{"parts":[{"text":"not json"}]}}]}}
            ]}}}
            """#
            let outcome = try await geminiTransport(app: app) { _ in
                ClientResponse(headers: ["Content-Type": "application/json"], body: ByteBuffer(string: body))
            }.outcome(ofBatch: "batches/abc-123")
            #expect(outcome == .finished([
                VisionBatchAnswer(key: "a", tags: ["sky"]),
                VisionBatchAnswer(key: "b", tags: nil),
                VisionBatchAnswer(key: "c", tags: nil),
            ]))

            let inMetadata = #"{"metadata":{"state":"JOB_STATE_SUCCEEDED","output":{"inlinedResponses":{"inlinedResponses":[{"response":{"candidates":[{"content":{"parts":[{"text":"[\"dragon\"]"}]}}]}}]}}}}"#
            let positional = try await geminiTransport(app: app) { _ in
                ClientResponse(headers: ["Content-Type": "application/json"], body: ByteBuffer(string: inMetadata))
            }.outcome(ofBatch: "batches/abc-123")
            #expect(positional == .finished([VisionBatchAnswer(key: nil, tags: ["dragon"])]))
        }
    }

    @Test("Polling errors are provider failures, and a missing batch is reported as failed")
    func batchPolling() async throws {
        try await withVisionApp { app in
            let limited = geminiTransport(app: app) { _ in ClientResponse(status: .tooManyRequests) }
            await #expect(throws: VisionTaggingError.providerUnavailable(reason: "status 429")) {
                try await limited.outcome(ofBatch: "batches/abc-123")
            }
            let missing = geminiTransport(app: app) { _ in ClientResponse(status: .notFound) }
            let missingOutcome = try await missing.outcome(ofBatch: "batches/abc-123")
            #expect(missingOutcome == .failed("NOT_FOUND"))
        }
    }

    @Test("Stored terms are lowercase short phrases without generic words or terms a longer one covers")
    func searchTerms() {
        #expect(VisionTags.searchTerms(for: [
            "Monochrome", "Blue sky", "blue", "neon-glow", "Wallpaper", "HD wallpaper", "lock screen", "art",
            "pixel art", "a very long phrase", "Sky", "sky", "",
        ]) == ["monochrome", "blue sky", "neon glow", "pixel art"])
        #expect(VisionTags.searchTerms(for: (0..<20).map { "tag \(UnicodeScalar(97 + $0)!)" }).count == VisionTags.limit)
        #expect(VisionTags.searchTerms(for: []) == [])
        #expect(VisionTags.searchTerms(for: ["glass", "hourglass", "sky", "skyline"]) == ["glass", "hourglass", "skyline"])
        #expect(VisionTags.searchTerms(for: ["iOS 16", "dark-mode", "dark", "Minimalist", "modern", "modern city"]) == ["dark", "modern city"])
    }

    @Test("Screen names are dropped whether written with a space, a hyphen or as one word")
    func screenNames() {
        #expect(VisionTags.searchTerms(for: [
            "home screen", "home-screen", "homescreen", "lock screen", "lock-screen", "lockscreen", "forest",
        ]) == ["forest"])
    }

    @Test("Nightly submission sends each waiting wallpaper once, in one stored batch")
    func submissionOnce() async throws {
        try await withBackendApp { app in
            let first = try await wallpaper("first", on: app.db)
            let second = try await wallpaper("second", on: app.db)
            _ = try await wallpaper("tagged", visionTags: [], on: app.db)
            let transport = StubVisionTransport()
            let worker = VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger)

            try await worker.submitWaiting()
            try await worker.submitWaiting()

            let batches = await transport.batches
            #expect(batches.count == 1)
            #expect(Set(batches.first?.map(\.key) ?? []) == [try first.requireID().uuidString, try second.requireID().uuidString])
            let stored = try await VisionTagBatch.query(on: app.db).all()
            #expect(stored.map(\.name) == ["batches/1"])
            #expect(Set(stored.first?.requests.map(\.wallpaperID) ?? []) == [try first.requireID(), try second.requireID()])
        }
    }

    @Test("A wallpaper whose thumbnail cannot be used is skipped and stays waiting")
    func unusableThumbnail() async throws {
        try await withBackendApp { app in
            let broken = try await wallpaper("broken", on: app.db)
            let sky = try await wallpaper("sky", on: app.db)
            let transport = StubVisionTransport(unusable: ["broken"])
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).submitWaiting()

            let batches = await transport.batches
            #expect(batches.first?.map(\.key) == [try sky.requireID().uuidString])
            #expect(try await Wallpaper.find(broken.id, on: app.db)?.visionTags == nil)
        }
    }

    @Test("Batches are split at 500 images")
    func imageLimit() async throws {
        try await withBackendApp { app in
            for index in 0..<501 { _ = try await wallpaper("wall\(index)", on: app.db) }
            let transport = StubVisionTransport()
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).submitWaiting()
            #expect(await transport.batches.map(\.count) == [500, 1])
        }
    }

    @Test("Batches are split before 10 MB of image bytes")
    func byteLimit() async throws {
        try await withBackendApp { app in
            for name in ["one", "two", "three"] { _ = try await wallpaper(name, on: app.db) }
            let transport = StubVisionTransport(thumbnailBytes: 4 * 1_024 * 1_024)
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).submitWaiting()
            #expect(await transport.batches.map(\.count) == [2, 1])
        }
    }

    @Test("A refused batch stops the run, stores nothing for itself and leaves its wallpapers waiting")
    func refusedBatch() async throws {
        try await withBackendApp { app in
            for index in 0..<501 { _ = try await wallpaper("wall\(index)", on: app.db) }
            let transport = StubVisionTransport(acceptedBatches: 1)
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).submitWaiting()

            #expect(await transport.batches.count == 1)
            #expect(try await VisionTagBatch.query(on: app.db).count() == 1)
            #expect(try await VisionTagBatch.query(on: app.db).first()?.requests.count == 500)
        }
    }

    @Test("Finished batches store each answer matched by key, once, and are deleted")
    func collectionStoresTags() async throws {
        try await withBackendApp { app in
            let sky = try await wallpaper("sky", on: app.db)
            let dragon = try await wallpaper("dragon", on: app.db)
            try await sendBatch("batches/1", [sky, dragon], on: app.db)
            let transport = StubVisionTransport(outcomes: ["batches/1": .finished([
                VisionBatchAnswer(key: try dragon.requireID().uuidString, tags: ["Dragon"]),
                VisionBatchAnswer(key: try sky.requireID().uuidString, tags: ["Sky", "blue"]),
            ])])
            let worker = VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger)

            try await worker.collect()
            try await worker.collect()

            #expect(try await Wallpaper.find(sky.id, on: app.db)?.visionTags == ["sky", "blue"])
            #expect(try await Wallpaper.find(dragon.id, on: app.db)?.visionTags == ["dragon"])
            #expect(try await VisionTagBatch.query(on: app.db).count() == 0)
        }
    }

    @Test("Answers without keys are matched to requests by position")
    func collectionByPosition() async throws {
        try await withBackendApp { app in
            let sky = try await wallpaper("sky", on: app.db)
            let dragon = try await wallpaper("dragon", on: app.db)
            try await sendBatch("batches/1", [sky, dragon], on: app.db)
            let transport = StubVisionTransport(outcomes: ["batches/1": .finished([
                VisionBatchAnswer(key: nil, tags: ["sky"]),
                VisionBatchAnswer(key: nil, tags: ["dragon"]),
            ])])
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).collect()

            #expect(try await Wallpaper.find(sky.id, on: app.db)?.visionTags == ["sky"])
            #expect(try await Wallpaper.find(dragon.id, on: app.db)?.visionTags == ["dragon"])
        }
    }

    @Test("Keyless answers that do not match the request count keep the batch and store nothing")
    func collectionCountMismatch() async throws {
        try await withBackendApp { app in
            let sky = try await wallpaper("sky", on: app.db)
            let dragon = try await wallpaper("dragon", on: app.db)
            try await sendBatch("batches/1", [sky, dragon], on: app.db)
            let transport = StubVisionTransport(outcomes: ["batches/1": .finished([VisionBatchAnswer(key: nil, tags: ["sky"])])])
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).collect()

            #expect(try await Wallpaper.find(sky.id, on: app.db)?.visionTags == nil)
            #expect(try await VisionTagBatch.query(on: app.db).count() == 1)
        }
    }

    @Test("An answer without tags leaves only its wallpaper waiting")
    func collectionItemError() async throws {
        try await withBackendApp { app in
            let sky = try await wallpaper("sky", on: app.db)
            let dragon = try await wallpaper("dragon", on: app.db)
            try await sendBatch("batches/1", [sky, dragon], on: app.db)
            let transport = StubVisionTransport(outcomes: ["batches/1": .finished([
                VisionBatchAnswer(key: try sky.requireID().uuidString, tags: nil),
                VisionBatchAnswer(key: try dragon.requireID().uuidString, tags: ["dragon"]),
            ])])
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).collect()

            #expect(try await Wallpaper.find(sky.id, on: app.db)?.visionTags == nil)
            #expect(try await Wallpaper.find(dragon.id, on: app.db)?.visionTags == ["dragon"])
        }
    }

    @Test("Pending batches keep their rows, and failed batches are deleted with their wallpapers waiting")
    func collectionWaitsOrDrops() async throws {
        try await withBackendApp { app in
            let pending = try await wallpaper("pending", on: app.db)
            let failed = try await wallpaper("failed", on: app.db)
            try await sendBatch("batches/1", [pending], on: app.db)
            try await sendBatch("batches/2", [failed], on: app.db)
            let transport = StubVisionTransport(outcomes: ["batches/2": .failed("FAILED")])
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).collect()

            let rows = try await VisionTagBatch.query(on: app.db).all()
            #expect(rows.map(\.name) == ["batches/1"])
            #expect(try await Wallpaper.find(pending.id, on: app.db)?.visionTags == nil)
            #expect(try await Wallpaper.find(failed.id, on: app.db)?.visionTags == nil)
        }
    }

    @Test("A provider error while collecting keeps the batch for the next run")
    func collectionProviderError() async throws {
        try await withBackendApp { app in
            let sky = try await wallpaper("sky", on: app.db)
            try await sendBatch("batches/1", [sky], on: app.db)
            let transport = StubVisionTransport(outcomeError: .providerUnavailable(reason: "status 429"))
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).collect()

            #expect(try await VisionTagBatch.query(on: app.db).count() == 1)
            #expect(try await Wallpaper.find(sky.id, on: app.db)?.visionTags == nil)
        }
    }

    @Test("A batch that still cannot be collected after 3 days is dropped and its wallpapers wait for the next night")
    func collectionAbandonsOldBatch() async throws {
        try await withBackendApp { app in
            let old = try await wallpaper("old", on: app.db)
            let recent = try await wallpaper("recent", on: app.db)
            try await sendBatch("batches/1", [old], createdAt: Date.now.addingTimeInterval(-3 * 86_400 - 60), on: app.db)
            try await sendBatch("batches/2", [recent], on: app.db)
            let transport = StubVisionTransport(outcomeError: .providerUnavailable(reason: "status 500"))
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).collect()

            #expect(try await VisionTagBatch.query(on: app.db).all().map(\.name) == ["batches/2"])
            #expect(try await Wallpaper.find(old.id, on: app.db)?.visionTags == nil)
        }
    }

    @Test("Submission stops downloading after 20 thumbnails fail in a row")
    func downloadFailureLimit() async throws {
        try await withBackendApp { app in
            var names: Set<String> = []
            for index in 0..<25 {
                names.insert("broken\(index)")
                _ = try await wallpaper("broken\(index)", on: app.db)
            }
            let transport = StubVisionTransport(unusable: names)
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).submitWaiting()

            #expect(await transport.thumbnailRequests == 20)
            #expect(await transport.batches.isEmpty)
            #expect(try await VisionTagBatch.query(on: app.db).count() == 0)
        }
    }

    @Test("A wallpaper whose thumbnail changed or that was tagged meanwhile keeps its current tags")
    func collectionKeepsEdits() async throws {
        try await withBackendApp { app in
            let replaced = try await wallpaper("before", on: app.db)
            let tagged = try await wallpaper("tagged", on: app.db)
            try await sendBatch("batches/1", [replaced, tagged], on: app.db)
            try await Wallpaper.query(on: app.db).filter(\.$id == replaced.requireID())
                .set(\.$proxyImageURL, to: URL(string: "https://imagedelivery.net/account/after/thumbnail")!)
                .update()
            tagged.visionTags = ["original"]
            try await tagged.save(on: app.db)
            let answer = ["sky"]
            let transport = StubVisionTransport(outcomes: ["batches/1": .finished([
                VisionBatchAnswer(key: try replaced.requireID().uuidString, tags: answer),
                VisionBatchAnswer(key: try tagged.requireID().uuidString, tags: answer),
            ])])
            try await VisionTaggingWorker(database: app.db, transport: transport, logger: app.logger).collect()

            #expect(try await Wallpaper.find(replaced.id, on: app.db)?.visionTags == nil)
            #expect(try await Wallpaper.find(tagged.id, on: app.db)?.visionTags == ["original"])
        }
    }

    @Test("Replacing a wallpaper's image clears its vision tags")
    func imageReplacement() async throws {
        try await withBackendApp { app in
            let owner = User(clerkID: "vision_owner", name: "Owner",
                             imageURL: URL(string: "https://example.com/owner.png")!, color: "blue")
            owner.isTeamMember = true
            try await owner.create(on: app.db)
            let key = try User.AccessKey(name: "Vision test", key: "sk_vision_owner")
            key.$user.id = try owner.requireID()
            try await key.create(on: app.db)
            let wall = try await wallpaper("original", visionTags: ["sky"], on: app.db)
            wall.ownerID = try owner.requireID()
            try await wall.save(on: app.db)
            try await wall.$artists.attach(owner, on: app.db)

            try await app.testing().test(.PUT, "v1/wallpapers/url/\(wall.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_vision_owner")
                try $0.content.encode(WallpaperUpdateWithURLDTOV1(name: "Renamed"))
            }, afterResponse: { #expect($0.status == .ok) })
            try await app.testing().test(.PUT, "v1/wallpapers/url/\(wall.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_vision_owner")
                try $0.content.encode(WallpaperUpdateWithURLDTOV1(imageURL: wall.imageURL, proxyImageURL: wall.proxyImageURL))
            }, afterResponse: { #expect($0.status == .ok) })
            #expect(try await Wallpaper.find(wall.id, on: app.db)?.visionTags == ["sky"])

            // Non-Cloudflare HTTPS URLs skip the upload registry, keeping the fixture small.
            let newImage = URL(string: "https://example.com/replacement.png")!
            let newThumbnail = URL(string: "https://example.com/replacement-thumbnail.png")!
            try await app.testing().test(.PUT, "v1/wallpapers/url/\(wall.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_vision_owner")
                try $0.content.encode(WallpaperUpdateWithURLDTOV1(imageURL: newImage, proxyImageURL: newThumbnail))
            }, afterResponse: { #expect($0.status == .ok) })
            #expect(try await Wallpaper.find(wall.id, on: app.db)?.visionTags == nil)
        }
    }

    private func wallpaper(_ name: String, visionTags: [String]? = nil, on db: any Database) async throws -> Wallpaper {
        let wallpaper = Wallpaper(lastUpdateDate: Date(timeIntervalSince1970: 1_700_000_000), name: name,
                                  imageURL: URL(string: "https://imagedelivery.net/account/\(name)/public")!,
                                  proxyImageURL: URL(string: "https://imagedelivery.net/account/\(name)/thumbnail")!,
                                  aiUse: "none", tags: [], keywords: [])
        wallpaper.visionTags = visionTags
        try await wallpaper.create(on: db)
        return wallpaper
    }

    private func sendBatch(_ name: String, _ wallpapers: [Wallpaper], createdAt: Date? = nil, on db: any Database) async throws {
        let entries = try wallpapers.map {
            VisionTagBatch.Entry(wallpaperID: try $0.requireID(), imageURL: $0.proxyImageURL.absoluteString)
        }
        let batch = VisionTagBatch(name: name, requests: entries)
        if let createdAt { batch.createdAt = createdAt }
        try await batch.create(on: db)
    }

    private func withVisionApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await makeTestApplication()
        do { try await test(app) } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private func geminiTransport(app: Application,
                                 _ respond: @escaping @Sendable (ClientRequest) async throws -> ClientResponse)
        -> GeminiVisionTransport<TestHTTPClient> {
        GeminiVisionTransport(client: TestHTTPClient(eventLoop: app.eventLoopGroup.next(), respond: respond),
                              apiKey: "test-only", model: "gemini-test")
    }
}

private actor VisionRequestRecorder {
    var requests: [ClientRequest] = []
    func record(_ request: ClientRequest) { requests.append(request) }
}

private actor StubVisionTransport: VisionTaggingTransport {
    private(set) var batches: [[(key: String, thumbnail: VisionThumbnail)]] = []
    private(set) var thumbnailRequests = 0
    private let thumbnailBytes: Int
    private let unusable: Set<String>
    private let acceptedBatches: Int
    private let outcomes: [String: VisionBatchOutcome]
    private let outcomeError: VisionTaggingError?

    init(thumbnailBytes: Int = 1, unusable: Set<String> = [], acceptedBatches: Int = .max,
         outcomes: [String: VisionBatchOutcome] = [:], outcomeError: VisionTaggingError? = nil) {
        self.thumbnailBytes = thumbnailBytes
        self.unusable = unusable
        self.acceptedBatches = acceptedBatches
        self.outcomes = outcomes
        self.outcomeError = outcomeError
    }

    func thumbnail(at imageURL: URL) async throws -> VisionThumbnail {
        thumbnailRequests += 1
        // The wallpaper name is the path segment before the variant.
        if unusable.contains(imageURL.deletingLastPathComponent().lastPathComponent) {
            throw VisionTaggingError.thumbnailUnusable
        }
        return VisionThumbnail(data: Data(count: thumbnailBytes), mimeType: "image/png")
    }

    func submit(_ images: [(key: String, thumbnail: VisionThumbnail)]) async throws -> String {
        guard batches.count < acceptedBatches else { throw VisionTaggingError.providerUnavailable(reason: "status 403") }
        batches.append(images)
        return "batches/\(batches.count)"
    }

    func outcome(ofBatch name: String) async throws -> VisionBatchOutcome {
        if let outcomeError { throw outcomeError }
        return outcomes[name] ?? .pending
    }
}
