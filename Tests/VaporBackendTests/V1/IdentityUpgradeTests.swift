@testable import VaporBackend
import Fluent
import FluentPostgresDriver
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Identity migration upgrade", .serialized)
struct V1IdentityUpgradeTests {
    @Test("Existing records retain visibility without inferred owners or privileges")
    func upgradeExistingCatalog() async throws {
        _ = try requireTestDatabaseURL()
        let app = try await makeTestApplication()
        do {
            try app.databases.use(.postgres(url: requireTestDatabaseURL()), as: .psql)
            // Historical schema without the newly introduced identity/ownership columns.
            app.migrations.add(WallpaperCollection.CreateMigration())
            app.migrations.add(Wallpaper.CreateMigration())
            app.migrations.add(User.CreateMigration())
            app.migrations.add(User.AddSocialPaymentFields())
            app.migrations.add(User.AccessKey.migrations)
            app.migrations.add(WallpaperCollectionWallpaperPivot.migrations)
            app.migrations.add(WallpaperArtistPivot.migrations)
            try await app.autoMigrate()
            let existingUser = LegacyUser()
            existingUser.id = UUID(uuidString: "11111111-1111-1111-1111-111111111111")
            existingUser.clerkID = "existing_subject"
            existingUser.name = "Existing artist"
            existingUser.imageURL = "https://example.com/a.png"
            existingUser.color = "primary"
            existingUser.github = "legacy-github"
            existingUser.paypal = "legacy-paypal"
            existingUser.roles = ["developer"]
            existingUser.isTeamMember = true
            existingUser.authorizedPublishers = [UUID(uuidString: "22222222-2222-2222-2222-222222222222")!]
            try await existingUser.save(on: app.db)

            let existingCollection = LegacyCollection()
            existingCollection.id = UUID(uuidString: "33333333-3333-3333-3333-333333333333")
            existingCollection.lastUpdateDate = Date()
            existingCollection.name = "Existing collection"
            existingCollection.isExclusive = false
            existingCollection.aiUse = "none"
            existingCollection.tags = [" Nature ", "", "BLUE"]
            try await existingCollection.save(on: app.db)
            let existingWallpaper = LegacyWallpaper()
            existingWallpaper.lastUpdateDate = Date()
            existingWallpaper.name = "Existing wallpaper"
            existingWallpaper.imageURL = "https://example.com/wallpaper.png"
            existingWallpaper.proxyImageURL = "https://example.com/proxy.png"
            existingWallpaper.aiUse = "none"
            existingWallpaper.tags = [" Warm ", ""]
            existingWallpaper.keywords = [" SUNSET", "Sky "]
            try await existingWallpaper.save(on: app.db)

            app.migrations.add(WallpaperCollection.AddStringBackedLists())
            app.migrations.add(WallpaperCollection.AddIsApproved())
            app.migrations.add(Wallpaper.AddStringBackedLists())
            try await app.autoMigrate()
            // This is the deployed pre-PR schema: list and approval migrations already recorded.
            for name in ["Unlinked one", "Unlinked two"] {
                let unlinked = LegacyUser()
                unlinked.clerkID = nil
                unlinked.name = name
                unlinked.imageURL = "https://example.com/imported.png"
                unlinked.color = "primary"
                unlinked.roles = []
                unlinked.isTeamMember = false
                unlinked.authorizedPublishers = []
                try await unlinked.create(on: app.db)
            }
            let pending = LegacyCollection()
            pending.lastUpdateDate = Date(timeIntervalSince1970: 1_700_000_000)
            pending.name = "Pending legacy collection"
            pending.isExclusive = true
            pending.aiUse = "none"
            pending.tags = []
            try await pending.create(on: app.db)
            try await LegacyApproval.query(on: app.db).filter(\.$id == pending.requireID())
                .set(\.$isApproved, to: false).update()
            let credit = WallpaperArtistPivot()
            credit.$artist.id = try existingUser.requireID()
            credit.$wallpaper.id = try existingWallpaper.requireID()
            try await credit.create(on: app.db)
            let membership = WallpaperCollectionWallpaperPivot()
            membership.$wallpaperCollection.id = try existingCollection.requireID()
            membership.$wallpaper.id = try existingWallpaper.requireID()
            try await membership.create(on: app.db)
            let key = try User.AccessKey(name: "Existing key", key: "sk_legacy_upgrade")
            key.$user.id = try existingUser.requireID()
            try await key.create(on: app.db)
            let originalWallpaper = try #require(try await LegacyWallpaper.find(existingWallpaper.id, on: app.db))
            let originalCollection = try #require(try await LegacyCollection.find(existingCollection.id, on: app.db))

            app.migrations.add(User.AddAccessRole())
            app.migrations.add(User.AddVerifiedArtist())
            app.migrations.add(CollaborationGrant.Migration())
            app.migrations.add(OwnershipAssignment.Migration())
            try await app.autoMigrate()
            let user = try #require(try await User.find(UUID(uuidString: "11111111-1111-1111-1111-111111111111"), on: app.db))
            #expect(user.accessRole == .member)
            #expect(!user.isVerifiedArtist)
            #expect(user.roles == [.developer])
            #expect(user.name == existingUser.name)
            #expect(user.imageURL.absoluteString == existingUser.imageURL)
            #expect(user.color == existingUser.color)
            #expect(user.isTeamMember == existingUser.isTeamMember)
            #expect(user.socials.github == "legacy-github")
            #expect(user.socials.paypal == "legacy-paypal")
            #expect(try await User.query(on: app.db).filter(\.$clerkID == nil).count() == 2)
            #expect(user.clerkID == "existing_subject")
            let collection = try #require(try await CatalogSnapshot.find(existingCollection.id, on: app.db))
            #expect(collection.ownerID == nil)
            #expect(collection.isApproved)
            #expect(collection.tagsString == "nature,blue")
            let wallpaper = try #require(try await WallpaperSnapshot.find(existingWallpaper.id, on: app.db))
            #expect(wallpaper.tagsString == "warm")
            #expect(wallpaper.keywordsString == "sunset,sky")
            #expect(try await CollaborationGrant.query(on: app.db).count() == 0)
            // Continue through replication and operations, then exercise the migrated catalog.
            // Register only newer collection migrations because duplicates break revert ordering.
            let historicalCollectionMigrations = Set([
                WallpaperCollection.CreateMigration().name,
                WallpaperCollection.AddStringBackedLists().name,
                WallpaperCollection.AddIsApproved().name
            ])
            app.migrations.add(WallpaperCollection.migrations.filter { !historicalCollectionMigrations.contains($0.name) })
            app.migrations.add(Wallpaper.AddCreationDate())
            app.migrations.add(Wallpaper.AddVisionTags())
            app.migrations.add(ReplicationOutbox.migrations)
            app.migrations.add(ImportRecord.migrations)
            app.migrations.add(ModerationEvent.migrations)
            app.migrations.add(UploadAsset.migrations)
            app.migrations.add(VisionTagBatch.migrations)
            try await app.autoMigrate()
            try await app.autoMigrate()
            let migratedWall = try #require(try await Wallpaper.find(existingWallpaper.id, on: app.db))
            let migratedCollection = try #require(try await WallpaperCollection.find(existingCollection.id, on: app.db))
            let migratedPending = try #require(try await WallpaperCollection.find(pending.id, on: app.db))
            #expect(migratedCollection.name == originalCollection.name)
            #expect(migratedCollection.collectionDescription == nil)
            #expect(migratedPending.collectionDescription == nil)
            #expect(migratedCollection.storedTags == originalCollection.tags)
            #expect(migratedWall.storedTags == originalWallpaper.tags)
            #expect(migratedWall.storedKeywords == originalWallpaper.keywords)
            #expect(migratedWall.name == originalWallpaper.name)
            #expect(migratedWall.imageURL.absoluteString == originalWallpaper.imageURL)
            #expect(migratedWall.proxyImageURL.absoluteString == originalWallpaper.proxyImageURL)
            #expect(migratedWall.lastUpdateDate == originalWallpaper.lastUpdateDate)
            #expect(migratedCollection.lastUpdateDate == originalCollection.lastUpdateDate)
            #expect(migratedCollection.isApproved)
            #expect(!migratedPending.isApproved)
            #expect(migratedPending.ownerID == nil)
            #expect(migratedWall.ownerID == nil)
            #expect(user.authorizedPublishers == existingUser.authorizedPublishers)
            #expect(try await WallpaperArtistPivot.query(on: app.db).count() == 1)
            #expect(try await WallpaperCollectionWallpaperPivot.query(on: app.db).count() == 1)
            #expect(try await User.AccessKey.query(on: app.db).count() == 1)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 0)
            #expect(try await ImportRecord.query(on: app.db).count() == 0)
            #expect(try await UploadAsset.query(on: app.db).count() == 0)
            #expect(try await ModerationEvent.query(on: app.db).count() == 0)
            try routes(app)
            try await app.testing().test(.GET, "v1/wallpapers/\(migratedWall.requireID())") { response async throws in
                #expect(response.status == .ok)
                let dto = try response.content.decode(WallpaperDTOV1.self)
                #expect(dto.id == migratedWall.id)
            }
            try await app.testing().test(.GET, "v1/collections/\(migratedPending.requireID())") { response in
                #expect(response.status == .notFound)
            }
            try await app.testing().test(.GET, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_legacy_upgrade")
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(UserDTOV1.self).id == existingUser.id)
            })
            let preciseDate = Date(timeIntervalSince1970: 1_700_000_000.125)
            try await Wallpaper.query(on: app.db).filter(\.$id == migratedWall.requireID())
                .set(\.$lastUpdateDate, to: preciseDate).update()
            #expect(try await Wallpaper.find(migratedWall.id, on: app.db)?.lastUpdateDate == preciseDate)
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Duplicate Clerk IDs fail without leaving a partial migration and can be reconciled")
    func duplicateIdentityRecovery() async throws {
        _ = try requireTestDatabaseURL()
        let app = try await makeTestApplication()
        do {
            try app.databases.use(.postgres(url: requireTestDatabaseURL()), as: .psql)
            app.migrations.add(User.CreateMigration())
            app.migrations.add(User.AddSocialPaymentFields())
            try await app.autoMigrate()
            var identities: [LegacyUser] = []
            for name in ["First existing account", "Second existing account"] {
                let user = LegacyUser()
                user.clerkID = "duplicate_subject"
                user.name = name
                user.imageURL = "https://example.com/legacy.png"
                user.color = "blue"
                user.roles = []
                user.isTeamMember = false
                user.authorizedPublishers = []
                try await user.create(on: app.db)
                identities.append(user)
            }
            app.migrations.add(User.AddAccessRole())
            await #expect(throws: (any Error).self) { try await app.autoMigrate() }
            #expect(try await LegacyUser.query(on: app.db).count() == 2)
            // Reconcile the identity collision, then retry the same recorded migration.
            identities[1].clerkID = "reconciled_subject"
            try await identities[1].save(on: app.db)
            try await app.autoMigrate()
            app.migrations.add(User.AddVerifiedArtist())
            try await app.autoMigrate()
            #expect(try await User.query(on: app.db).count() == 2)
            for identity in identities {
                let user = try #require(try await User.find(identity.id, on: app.db))
                #expect(user.name == identity.name)
                #expect(user.accessRole == .member)
                #expect(!user.isVerifiedArtist)
            }
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private final class LegacyApproval: Model, @unchecked Sendable {
        static let schema = WallpaperCollection.schema
        @ID var id: UUID?
        @OptionalField(key: "is_approved") var isApproved: Bool?
        init() {}
    }

    // These fixtures intentionally describe the historical schema, not today's models.
    private final class LegacyUser: Model, @unchecked Sendable {
        static let schema = User.schema

        @ID var id: UUID?
        @Field(key: "clerk_id") var clerkID: String?
        @Field(key: "name") var name: String
        @Field(key: "image_url") var imageURL: String
        @Field(key: "color") var color: String
        @Field(key: "roles") var roles: [String]
        @Field(key: "is_team_member") var isTeamMember: Bool
        @Field(key: "authorized_publishers") var authorizedPublishers: [UUID]
        @OptionalField(key: "socials_github") var github: String?
        @OptionalField(key: "socials_paypal") var paypal: String?

        init() {}
    }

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

    private final class CatalogSnapshot: Model, @unchecked Sendable {
        static let schema = WallpaperCollection.schema

        @ID var id: UUID?
        @OptionalField(key: "owner_id") var ownerID: UUID?
        @Field(key: "is_approved") var isApproved: Bool
        @OptionalField(key: "tags_string") var tagsString: String?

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

    private final class WallpaperSnapshot: Model, @unchecked Sendable {
        static let schema = Wallpaper.schema

        @ID var id: UUID?
        @OptionalField(key: "tags_string") var tagsString: String?
        @OptionalField(key: "keywords_string") var keywordsString: String?

        init() {}
    }

}
