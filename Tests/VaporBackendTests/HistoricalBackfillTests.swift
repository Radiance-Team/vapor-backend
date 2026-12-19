@testable import VaporBackend
import Fluent
import FluentPostgresDriver
import Testing
import Vapor

@Suite("Historical catalog backfills", .serialized)
struct HistoricalBackfillTests {
    @Test("Existing published and unpublished collections retain data and default announcements off", arguments: [true, false])
    func upgradePopulatedCatalog(approved: Bool) async throws {
        _ = try requireTestDatabaseURL()
        let app = try await makeTestApplication()
        do {
            try app.databases.use(.postgres(url: requireTestDatabaseURL()), as: .psql)
            app.migrations.add(WallpaperCollection.CreateMigration())
            app.migrations.add(Wallpaper.CreateMigration())
            try await app.autoMigrate()

            let collection = LegacyCollection()
            collection.lastUpdateDate = Date(timeIntervalSince1970: 86_400)
            collection.name = "Existing collection"
            collection.isExclusive = true
            collection.aiUse = "none"
            collection.tags = [" Nature ", "", "BLUE"]
            try await collection.create(on: app.db)

            let wallpaper = LegacyWallpaper()
            wallpaper.lastUpdateDate = collection.lastUpdateDate
            wallpaper.name = "Existing wallpaper"
            wallpaper.imageURL = "https://example.com/image.png"
            wallpaper.proxyImageURL = "https://example.com/proxy.png"
            wallpaper.aiUse = "none"
            wallpaper.tags = [" Warm ", ""]
            wallpaper.keywords = [" SUNSET", "Sky "]
            try await wallpaper.create(on: app.db)

            app.migrations.add(WallpaperCollection.AddStringBackedLists())
            app.migrations.add(WallpaperCollection.AddIsApproved())
            app.migrations.add(WallpaperCollection.AddDescription())
            app.migrations.add(WallpaperCollection.AddCollectionWallpaperSize())
            app.migrations.add(Wallpaper.AddStringBackedLists())
            try await app.autoMigrate()
            if !approved {
                try await WallpaperCollection.query(on: app.db)
                    .filter(\.$id == collection.requireID()).set(\.$isApproved, to: false).update()
            }
            let dateBeforeNotification = try #require(try await LegacyCollection.find(collection.id, on: app.db)).lastUpdateDate
            app.migrations.add(WallpaperCollection.AddPublicationNotification())
            try await app.autoMigrate()
            try await app.autoMigrate()

            // Select only fields present at this point in migration history.
            let migratedCollection = try #require(try await WallpaperCollection.query(on: app.db)
                .filter(\.$id == collection.requireID())
                .field(\.$name).field(\.$storedTags).field(\.$tagsString).field(\.$isApproved)
                .field(\.$collectionDescription).field(\.$shouldSendPublicationNotification).field(\.$lastUpdateDate)
                .first())
            #expect(migratedCollection.name == collection.name)
            #expect(migratedCollection.storedTags == collection.tags)
            #expect(migratedCollection.tagsString == "nature,blue")
            #expect(migratedCollection.isApproved == approved)
            #expect(migratedCollection.collectionDescription == nil)
            #expect(migratedCollection.shouldSendPublicationNotification == false)
            #expect(migratedCollection.lastUpdateDate == dateBeforeNotification)
            try await WallpaperCollection.query(on: app.db)
                .filter(\.$id == collection.requireID())
                .set(\.$collectionDescription, to: "New text for an existing collection")
                .update()
            let describedCollection = try #require(try await WallpaperCollection.query(on: app.db)
                .filter(\.$id == collection.requireID()).field(\.$collectionDescription).first())
            #expect(describedCollection.collectionDescription == "New text for an existing collection")
            let migratedWallpaper = try #require(try await Wallpaper.query(on: app.db)
                .filter(\.$id == wallpaper.requireID())
                .field(\.$name).field(\.$imageURL).field(\.$proxyImageURL)
                .field(\.$storedTags).field(\.$storedKeywords)
                .field(\.$tagsString).field(\.$keywordsString)
                .first())
            #expect(migratedWallpaper.name == wallpaper.name)
            #expect(migratedWallpaper.imageURL.absoluteString == wallpaper.imageURL)
            #expect(migratedWallpaper.proxyImageURL.absoluteString == wallpaper.proxyImageURL)
            #expect(migratedWallpaper.storedTags == wallpaper.tags)
            #expect(migratedWallpaper.storedKeywords == wallpaper.keywords)
            #expect(migratedWallpaper.tagsString == "warm")
            #expect(migratedWallpaper.keywordsString == "sunset,sky")
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    // Fixtures deliberately omit columns introduced by the backfills under test.
    private final class LegacyCollection: Model, @unchecked Sendable {
        static let schema = WallpaperCollection.schema

        @ID var id: UUID?
        @Field(key: "last_update_date") var lastUpdateDate: Date
        @Field(key: "name") var name: String
        @Field(key: "is_exclusive") var isExclusive: Bool
        @Field(key: "ai_use") var aiUse: String
        @Field(key: "tags") var tags: [String]

        init() {}
    }

    private final class LegacyWallpaper: Model, @unchecked Sendable {
        static let schema = Wallpaper.schema

        @ID var id: UUID?
        @Field(key: "last_update_date") var lastUpdateDate: Date
        @Field(key: "name") var name: String
        @Field(key: "image_url") var imageURL: String
        @Field(key: "proxy_image_url") var proxyImageURL: String
        @Field(key: "ai_use") var aiUse: String
        @Field(key: "tags") var tags: [String]
        @Field(key: "keywords") var keywords: [String]

        init() {}
    }
}
