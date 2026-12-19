@testable import VaporBackend
import Fluent
import Testing
import Vapor

@Suite("Clerk provisioning", .serialized)
struct ClerkProvisioningTests {
    private func identity(_ id: String) throws -> ClerkProvisioning.ClerkUser {
        let json = """
        {"id":"\(id)","first_name":"New","last_name":"Artist","image_url":"https://example.com/avatar.png"}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ClerkProvisioning.ClerkUser.self, from: Data(json.utf8))
    }

    @Test("Clerk responses decode snake-case name and avatar fields")
    func identityFields() async throws {
        let app = try await makeTestApplication()
        app.clients.use { app in
            TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { _ in
                ClientResponse(headers: ["Content-Type": "application/json"], body: ByteBuffer(string: """
                {"id":"clerk_one","first_name":"New","last_name":"Artist","image_url":"https://example.com/avatar.png"}
                """))
            }
        }
        do {
            let req = Request(application: app, on: app.eventLoopGroup.next())
            let user = try await ClerkProvisioning.fetchIdentity(subject: "clerk_one", secret: "test-only", on: req)
            #expect(user.id == "clerk_one")
            #expect(user.firstName == "New")
            #expect(user.lastName == "Artist")
            #expect(user.imageUrl == "https://example.com/avatar.png")
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Clerk failures stay retryable and do not disclose upstream responses")
    func clerkFailure() async throws {
        let app = try await makeTestApplication()
        app.clients.use { app in
            TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                #expect(request.url.string == "https://api.clerk.com/v1/users/user%2Ftest")
                #expect(request.headers.bearerAuthorization?.token == "test-only")
                return ClientResponse(status: .tooManyRequests, body: ByteBuffer(string: "private upstream details"))
            }
        }
        do {
            let req = Request(application: app, on: app.eventLoopGroup.next())
            do {
                _ = try await ClerkProvisioning.fetchIdentity(subject: "user/test", secret: "test-only", on: req)
                Issue.record("Expected a retryable error")
            } catch let error as Abort {
                #expect(error.status == .serviceUnavailable)
                #expect(!error.reason.contains("private upstream details"))
            }
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("First requests reuse Clerk-linked imports and converge under races")
    func provisioning() async throws {
        try await withBackendApp { app in
            let imported = User(clerkID: "clerk_one", name: "Original Artist", imageURL: URL(string: "https://example.com/original.png")!, color: "blue", roles: [.artist], isTeamMember: true)
            try await imported.create(on: app.db)
            let linked = try await ClerkProvisioning.provision(identity("clerk_one"), on: app.db)
            #expect(linked.id == imported.id)
            #expect(linked.name == "Original Artist")
            #expect(linked.color == "blue")
            #expect(linked.isTeamMember)
            #expect(linked.accessRole == .member)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 0)
            let newIdentity = try identity("clerk_new")
            async let first = ClerkProvisioning.provision(newIdentity, on: app.db)
            async let second = ClerkProvisioning.provision(newIdentity, on: app.db)
            let (firstUser, secondUser) = try await (first, second)
            #expect(firstUser.id == secondUser.id)
            #expect(firstUser.accessRole == .member)
            #expect(!firstUser.isTeamMember)
            #expect(firstUser.roles.isEmpty)
            #expect(try await User.query(on: app.db).count() == 2)
            let mapping = try #require(try await FirebaseDocumentMapping.query(on: app.db).first())
            #expect(mapping.entityID == firstUser.id)
            #expect(mapping.documentID == "clerk_new")
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 1)
            let id = try firstUser.requireID()
            #expect(try await FirebaseReplication.projection(kind: .user, id: id, on: app.db).root == "Team/clerk_new")
            _ = try await ClerkProvisioning.provision(newIdentity, on: app.db)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 1)
            // Linked identities do not require a Clerk API call.
            let req = Request(application: app, on: app.eventLoopGroup.next())
            let existing = try await ClerkProvisioning.resolve(subject: "clerk_one", on: req)
            #expect(existing.id == imported.id)
        }
    }
}
