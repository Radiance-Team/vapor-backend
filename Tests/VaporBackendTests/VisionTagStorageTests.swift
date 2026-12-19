@testable import VaporBackend
import Fluent
import Queues
import Testing
import Vapor
import VaporTesting

@Suite("Vision tag storage", .serialized)
struct VisionTagStorageTests {
    @Test("Collected tags keep the update date and replace cached search results")
    func collectionKeepsUpdateDate() async throws {
        try await withBackendApp { app in
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            let image = URL(string: "https://imagedelivery.net/account/dragon/public")!
            let wallpaper = Wallpaper(name: "Untitled", imageURL: image, proxyImageURL: image,
                                      aiUse: "none", tags: [], keywords: [])
            try await wallpaper.create(on: app.db)
            let collection = WallpaperCollection(name: "Plain", isExclusive: false, aiUse: "none", tags: [],
                                                 isApproved: true)
            try await collection.create(on: app.db)
            try await collection.$wallpapers.attach(wallpaper, on: app.db) { $0.order = 0 }
            // Store an old update date without model hooks because creation sets it automatically.
            try await Wallpaper.query(on: app.db).set(\.$lastUpdateDate, to: date).update()
            let id = try wallpaper.requireID()
            try await VisionTagBatch(name: "batches/1", requests: [.init(wallpaperID: id, imageURL: image.absoluteString)])
                .create(on: app.db)
            #expect(try await searchResults("dragon", on: app).isEmpty)

            let worker = VisionTaggingWorker(database: app.db, transport: AnsweredVisionTransport(key: id.uuidString),
                                             logger: app.logger)
            try await VisionBatchCollectJob(worker: worker).run(context: QueueContext(
                queueName: .default, configuration: app.queues.configuration, application: app,
                logger: app.logger, on: app.eventLoopGroup.next()
            ))

            let stored = try #require(try await Wallpaper.find(id, on: app.db))
            #expect(stored.visionTags == ["dragon"])
            #expect(stored.lastUpdateDate == date)
            #expect(try await searchResults("dragon", on: app) == [id])
        }
    }

    private func searchResults(_ query: String, on app: Application) async throws -> [UUID] {
        var ids: [UUID] = []
        try await app.testing().test(.GET, "v1/wallpapers/search?q=\(query)") { response in
            #expect(response.status == .ok)
            ids = try response.content.decode(Page<WallpaperDTOV1>.self).items.compactMap(\.id)
        }
        return ids
    }
}

private struct AnsweredVisionTransport: VisionTaggingTransport {
    let key: String

    func thumbnail(at imageURL: URL) async throws -> VisionThumbnail { throw VisionTaggingError.thumbnailUnusable }
    func submit(_ images: [(key: String, thumbnail: VisionThumbnail)]) async throws -> String { "batches/1" }
    func outcome(ofBatch name: String) async throws -> VisionBatchOutcome {
        .finished([VisionBatchAnswer(key: key, tags: ["Dragon"])])
    }
}
