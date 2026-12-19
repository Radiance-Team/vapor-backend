@testable import VaporBackend
import Testing
import Vapor
import VaporTesting

@Suite("API v1: API versioning")
struct V1APIVersioningTests {
    @Test("Retired and unversioned API URLs return 404 while operational endpoints stay available")
    func legacyRoutesAreRemoved() async throws {
        let app = try await makeTestApplication()
        do {
            try routes(app)
            for path in ["me", "users", "wallpapers", "collections", "upload", "admin/import", "admin/user_test/me", "admin/by-id/test/me"] {
                try await app.testing().test(.GET, path) { response in
                    #expect(response.status == .notFound)
                }
            }
            for prefix in ["v1", "v1/admin/user_test", "v1/admin/by-id/00000000-0000-0000-0000-000000000001"] {
                for (method, suffix): (HTTPMethod, String) in [(.GET, "upload"), (.POST, "upload"), (.DELETE, "upload/image-id")] {
                    try await app.testing().test(method, "\(prefix)/\(suffix)") { response in
                        #expect(response.status == .notFound)
                    }
                }
            }
            try await app.testing().test(.POST, "generate-og") { response in
                #expect(response.status == .notFound)
            }
            try await app.testing().test(.GET, "v1/me") { response in
                #expect(response.status == .unauthorized)
            }
            let version = try await app.testing().sendRequest(.GET, "version")
            #expect(version.status == .ok)
            #expect(version.headers.contentType == .plainText)
            try await app.testing().test(.GET, "version.json") { response in
                #expect(response.status == .ok)
                #expect(response.headers.contentType == .json)
                let body = try response.content.decode([String: String].self)
                let commitHash = try #require(body["commit_hash"])
                #expect(!commitHash.isEmpty)
                #expect(version.body.string == "Running commit: \(commitHash)")
            }
            try await app.testing().test(.GET, "") { response in
                #expect(response.status == .movedPermanently)
                #expect(response.headers.first(name: .location) == "https://radiancewallpapers.com")
            }
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
