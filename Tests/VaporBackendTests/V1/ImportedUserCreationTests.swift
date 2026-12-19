@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Imported user creation", .serialized)
struct V1ImportedUserCreationTests {
    private let fixture = ImportedUserFixture()

    @Test("Administrators create unlinked profiles with stable IDs and public metadata")
    func createImportedUser() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let id = UUID()
            let body = """
            {"id":"\(id)","name":"  Imported artist  ","imageURL":"https://example.com/import.png",
             "color":"blue","roles":["artist"],"isTeamMember":true,"primaryRole":"artist","order":3,
             "longDescription":"Biography","shortDescription":"Artist","socials":{"github":"https://github.com/imported"},
             "clerkID":"ignored_subject","accessRole":"admin","authorizedPublishers":["\(id)"]}
            """
            try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: body)
            }, afterResponse: { response async throws in
                #expect(response.status == .created)
                let profile = try response.content.decode(UserDTOV1.self)
                #expect(profile.id == id)
                #expect(profile.name == "Imported artist")
                #expect(profile.socials?.github == "https://github.com/imported")
                #expect(profile.longDescription == "Biography")
                #expect(!response.body.string.contains("ignored_subject"))
            })
            let saved = try #require(try await User.find(id, on: app.db))
            #expect(saved.clerkID == nil)
            #expect(saved.accessRole == .member)
            #expect(saved.authorizedPublishers.isEmpty)
            #expect(saved.isTeamMember)
            #expect(saved.roles == [.artist])
            #expect(saved.primaryRole == .artist)
            #expect(saved.order == 3)
            #expect(saved.color == "blue")
            #expect(saved.imageURL.absoluteString == "https://example.com/import.png")
            let mapping = try #require(try await FirebaseDocumentMapping.query(on: app.db)
                .filter(\.$kind == .user).filter(\.$entityID == id).first())
            #expect(mapping.documentID == id.uuidString)
            #expect(try await FirebaseReplication.projection(kind: .user, id: id, on: app.db).root == "Team/\(id)")
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$entityID == id).count() == 1)
            #expect(try await User.AccessKey.query(on: app.db).filter(\.$user.$id == id).count() == 0)
            try await fixture.put(app, userID: id, subject: "created_subject", token: token)
            #expect(try await User.find(id, on: app.db)?.clerkID == "created_subject")
            #expect(try await FirebaseDocumentMapping.find(mapping.id, on: app.db)?.documentID == id.uuidString)
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$entityID == id).count() == 1)
        }
    }

    @Test("Minimal imports need no Clerk configuration and receive separate backend UUIDs")
    func createMinimalUsers() async throws {
        try await fixture.withApp(respond: { _ in
            Issue.record("Creating an unlinked user must not contact Clerk")
            throw Abort(.serviceUnavailable)
        }, test: { app in
            let (_, token) = try await fixture.admin(app)
            unsetenv("CLERK_SECRET_KEY")
            for _ in 0..<2 {
                try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    try $0.content.encode(["name": "Imported"])
                }, afterResponse: { response async throws in
                    #expect(response.status == .created)
                    let profile = try response.content.decode(UserDTOV1.self)
                    #expect(profile.id != nil)
                    #expect(profile.imageURL?.absoluteString == "about:blank")
                    #expect(profile.color == "primary")
                })
            }
            #expect(try await User.query(on: app.db).filter(\.$clerkID == nil).count() == 2)
            let mappings = try await FirebaseDocumentMapping.query(on: app.db).all()
            #expect(mappings.count == 2)
            #expect(Set(mappings.map(\.documentID)).count == 2)
            #expect(mappings.allSatisfy { $0.documentID == $0.entityID.uuidString })
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 2)
            #expect(try await UserClerkLink.query(on: app.db).count() == 0)
        })
    }

    @Test("Invalid and unauthorized creation cannot insert profiles")
    func rejectCreation() async throws {
        try await fixture.withApp { app in
            let (_, adminToken) = try await fixture.admin(app)
            let member = try await fixture.imported(app, clerkID: "member_subject")
            let token = try await fixture.key(for: member, on: app)
            for role in [AccessRole.member, .moderator] {
                member.accessRole = role
                try await member.save(on: app.db)
                try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    try $0.content.encode(["name": "Unauthorized"])
                }, afterResponse: { response async throws in #expect(response.status == .forbidden) })
            }
            try await app.testing().test(.POST, "v1/admin/users") { response async throws in
                #expect(response.status == .unauthorized)
            }
            for body in ["{}", "{\"name\":\" \"}", "{\"name\":\"Artist\",\"id\":\"invalid\"}"] {
                try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: adminToken)
                    $0.headers.contentType = .json
                    $0.body = ByteBuffer(string: body)
                }, afterResponse: { response async throws in #expect(response.status == .badRequest) })
            }
            #expect(try await User.query(on: app.db).count() == 2)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 0)
        }
    }

    @Test("Duplicate import requests cannot replace a profile or enqueue extra replication")
    func concurrentCreation() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let id = UUID()
            let statuses = try await withThrowingTaskGroup(of: HTTPStatus.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        let response = try await app.testing().sendRequest(.POST, "v1/admin/users", beforeRequest: {
                            $0.headers.bearerAuthorization = .init(token: token)
                            try $0.content.encode(["id": id.uuidString, "name": "Original"])
                        })
                        return response.status
                    }
                }
                var result: [UInt] = []
                for try await status in group { result.append(status.code) }
                return result.sorted()
            }
            #expect(statuses == [201, 409])
            try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(["id": id.uuidString, "name": "Replacement"])
            }, afterResponse: { response async throws in #expect(response.status == .conflict) })
            #expect(try await User.find(id, on: app.db)?.name == "Original")
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 1)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).first()?.documentID == id.uuidString)
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$entityID == id).count() == 1)
            #expect(try await User.query(on: app.db).count() == 2)
        }
    }

    @Test("A reserved generated destination rolls profile creation back without enqueueing work")
    func destinationConflictRollback() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let existing = try await fixture.imported(app)
            let id = UUID()
            try await FirebaseDocumentMapping(kind: .user, entityID: existing.requireID(), documentID: id.uuidString)
                .create(on: app.db)
            try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                try $0.content.encode(["id": id.uuidString, "name": "New artist"])
            }, afterResponse: { response async throws in #expect(response.status == .conflict) })
            #expect(try await User.find(id, on: app.db) == nil)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 1)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }

    @Test("New profile mappings persist while replication is disabled or import mode pauses capture")
    func mappingWithoutDelivery() async throws {
        let previousImport = Environment.get("CATALOG_IMPORT_ENABLED")
        defer {
            if let previousImport { setenv("CATALOG_IMPORT_ENABLED", previousImport, 1) }
            else { unsetenv("CATALOG_IMPORT_ENABLED") }
        }
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            setenv("FIREBASE_REPLICATION_ENABLED", "false", 1)
            for importing in [false, true] {
                if importing {
                    setenv("FIREBASE_REPLICATION_ENABLED", "true", 1)
                    setenv("CATALOG_IMPORT_ENABLED", "true", 1)
                }
                try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    try $0.content.encode(["name": "New community artist"])
                }, afterResponse: { response async throws in #expect(response.status == .created) })
            }
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 2)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }
}
