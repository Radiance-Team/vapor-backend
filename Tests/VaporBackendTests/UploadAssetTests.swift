@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("Owned upload registry", .serialized)
struct UploadAssetTests {

    @Test("Only ready owned assets validate and every delivery variant protects references")
    func ownershipAndReferences() async throws {
        try await withBackendApp { app in
            let owner = User(clerkID: "upload-test", name: "Owner", imageURL: URL(string: "https://example.com/profile.png")!, color: "blue")
            try await owner.create(on: app.db)
            let ownerID = try owner.requireID()
            let asset = UploadAsset(ownerID: ownerID)
            #expect(UUID(uuidString: asset.providerID) == nil)
            try await asset.create(on: app.db)
            let publicURL = URL(string: "https://imagedelivery.net/account/\(asset.providerID)/public")!
            do {
                try await UploadAssets.validate([publicURL], ownerID: ownerID, on: app.db)
                Issue.record("An unfinished upload was accepted")
            } catch { #expect((error as? Abort)?.status == .forbidden) }
            asset.state = .ready
            try await asset.save(on: app.db)
            try await UploadAssets.validate([publicURL], ownerID: ownerID, on: app.db)
            do {
                try await UploadAssets.validate([publicURL], ownerID: UUID(), on: app.db)
                Issue.record("Another user's upload was accepted")
            } catch { #expect((error as? Abort)?.status == .forbidden) }
            #expect(try await !UploadAssets.referenced(asset, on: app.db))
            owner.imageURL = URL(string: "https://imagedelivery.net/account/\(asset.providerID)/thumbnail")!
            try await owner.save(on: app.db)
            #expect(try await UploadAssets.referenced(asset, on: app.db))
            asset.state = .deleting
            try await asset.save(on: app.db)
            do {
                try await UploadAssets.validate([publicURL], ownerID: ownerID, existingURLs: [publicURL], on: app.db)
                Issue.record("An asset pending deletion was accepted")
            } catch { #expect((error as? Abort)?.status == .forbidden) }
        }
    }

    @Test("Legacy references can be retained exactly without adopting unregistered images")
    func legacyReferences() async throws {
        try await withBackendApp { app in
            let legacyURL = URL(string: "https://imagedelivery.net/account/legacy-image/public")!
            let owner = User(clerkID: "legacy-upload-test", name: "Owner", imageURL: legacyURL, color: "blue")
            try await owner.create(on: app.db)
            let ownerID = try owner.requireID()
            try await app.db.transaction { db in
                try await DatabaseRows.lock(User.self, id: ownerID, on: db)
                let current = try #require(try await User.find(ownerID, on: db))
                try await UploadAssets.validate([legacyURL], ownerID: ownerID, existingURLs: [current.imageURL], on: db)
                do {
                    try await UploadAssets.validate([legacyURL], ownerID: ownerID, on: db)
                    Issue.record("An unregistered image was adopted")
                } catch { #expect((error as? Abort)?.status == .forbidden) }
                let otherVariant = URL(string: "https://imagedelivery.net/account/legacy-image/thumbnail")!
                do {
                    try await UploadAssets.validate([otherVariant], ownerID: ownerID, existingURLs: [current.imageURL], on: db)
                    Issue.record("An unregistered URL variant was adopted")
                } catch { #expect((error as? Abort)?.status == .forbidden) }
                #expect(try await UploadAsset.query(on: db).count() == 0)
            }
        }
    }

    @Test("Failed provider deletion preserves retry state; an already absent image completes cleanup")
    func deletionRetry() async throws {
        let names = ["CF_ACCOUNT_ID", "CF_API_KEY"]
        let previous = names.map { Environment.get($0) }
        setenv("CF_ACCOUNT_ID", "test-account", 1)
        setenv("CF_API_KEY", "test-only-not-a-credential", 1)
        defer {
            for (name, value) in zip(names, previous) {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        }
        try await withBackendApp { app in
            let owner = User(clerkID: "delete-retry-test", name: "Owner", imageURL: URL(string: "about:blank")!,
                             color: "blue", isTeamMember: true)
            try await owner.create(on: app.db)
            let token = try await ImportedUserFixture().key(for: owner, on: app)
            let asset = UploadAsset(ownerID: try owner.requireID())
            asset.state = .deleting
            try await asset.create(on: app.db)
            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { _ in
                    ClientResponse(status: .badGateway)
                }
            }
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { #expect($0.status == .badGateway) })
            #expect(try await UploadAsset.find(asset.id, on: app.db)?.state == .deleting)
            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { _ in
                    ClientResponse(status: .notFound)
                }
            }
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { #expect($0.status == .noContent) })
            #expect(try await UploadAsset.find(asset.id, on: app.db)?.state == .deleted)
        }
    }
}
