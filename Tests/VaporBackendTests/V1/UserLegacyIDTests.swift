@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: User Legacy ID mapping", .serialized)
struct V1UserLegacyIDTests {
    private let fixture = ImportedUserFixture()

    @Test("Unlinked artists can receive a mapping and retained profile updates resume")
    func mapUnlinkedArtist() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app)
            let id = try user.requireID()
            try await get(app, id: id, token: token, expectedLegacyID: nil)
            let receipt = ImportRecord(namespace: "reviewed-import", kind: .user, entityID: id, externalID: "legacy-artist")
            try await receipt.create(on: app.db)
            var blocked: [ReplicationOutbox] = []
            for _ in 0..<2 {
                let event = ReplicationOutbox(kind: .user, entityID: id)
                event.blockedReason = "team_mapping_required"
                event.attempts = 30
                event.nextAttemptAt = .distantFuture
                try await event.create(on: app.db)
                blocked.append(event)
            }
            let deletion = ReplicationOutbox(kind: .user, entityID: id, operation: .delete,
                                             remoteRoot: "Team/old", deletePaths: ["Team/old"])
            deletion.blockedReason = "invalid_document_id"
            try await deletion.create(on: app.db)
            let unrelated = ReplicationOutbox(kind: .user, entityID: UUID())
            unrelated.blockedReason = "team_mapping_required"
            try await unrelated.create(on: app.db)

            #expect(try await put(app, id: id, legacyID: "  legacy-artist  ", token: token) == .ok)
            try await get(app, id: id, token: token, expectedLegacyID: "legacy-artist")
            let mapping = try #require(try await FirebaseDocumentMapping.query(on: app.db).first())
            #expect(mapping.kind == .user)
            #expect(mapping.entityID == id)
            #expect(mapping.documentID == "legacy-artist")
            for event in blocked {
                let resumed = try #require(try await ReplicationOutbox.find(event.id, on: app.db))
                #expect(resumed.blockedReason == nil)
                #expect(resumed.attempts == 0)
                #expect(resumed.nextAttemptAt <= .now)
            }
            #expect(try await ReplicationOutbox.find(deletion.id, on: app.db)?.blockedReason == "invalid_document_id")
            #expect(try await ReplicationOutbox.find(unrelated.id, on: app.db)?.blockedReason == "team_mapping_required")
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 4)
            let profile = try #require(try await User.find(id, on: app.db))
            #expect(profile.clerkID == nil)
            #expect(profile.name == user.name)
            #expect(profile.roles == user.roles)
            #expect(try await ImportRecord.find(receipt.id, on: app.db)?.externalID == "legacy-artist")
            let projection = try await FirebaseReplication.projection(kind: .user, id: id, on: app.db)
            #expect(projection.root == "Team/legacy-artist")
            #expect(projection.documents.first?.fields["name"]?.stringValue == user.name)
            #expect(try await put(app, id: id, legacyID: "legacy-artist", token: token) == .ok)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 1)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 4)
        }
    }

    @Test("New destinations queue one profile update and preserve document-ID case")
    func queueNewDestination() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app)
            let id = try user.requireID()
            #expect(try await put(app, id: id, legacyID: "CaseSensitiveID", token: token) == .ok)
            #expect(try await put(app, id: id, legacyID: "CaseSensitiveID", token: token) == .ok)
            let event = try #require(try await ReplicationOutbox.query(on: app.db).first())
            #expect(event.kind == .user)
            #expect(event.entityID == id)
            #expect(event.operation == .update)
            #expect(event.blockedReason == nil)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
            try await get(app, id: id, token: token, expectedLegacyID: "CaseSensitiveID")
            try await app.testing().test(.GET, "v1/users/\(id)") { response async throws in
                #expect(response.status == .ok)
                #expect(!response.body.string.contains("legacyID"))
                #expect(!response.body.string.contains("CaseSensitiveID"))
            }
        }
    }

    @Test("Legacy IDs cannot be replaced or assigned to two user profiles")
    func mappingConflicts() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let first = try await fixture.imported(app)
            let second = try await fixture.imported(app)
            let firstID = try first.requireID()
            let secondID = try second.requireID()
            #expect(try await put(app, id: firstID, legacyID: "shared-id", token: token) == .ok)
            #expect(try await put(app, id: secondID, legacyID: "shared-id", token: token) == .conflict)
            #expect(try await put(app, id: firstID, legacyID: "replacement", token: token) == .conflict)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 1)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
            try await get(app, id: firstID, token: token, expectedLegacyID: "shared-id")
            try await get(app, id: secondID, token: token, expectedLegacyID: nil)
        }
    }

    @Test("Only administrators can inspect or assign Legacy IDs")
    func authorization() async throws {
        try await fixture.withApp { app in
            let target = try await fixture.imported(app)
            let id = try target.requireID()
            let member = try await fixture.imported(app, clerkID: "member")
            let token = try await fixture.key(for: member, on: app)
            for role in [AccessRole.member, .moderator] {
                member.accessRole = role
                try await member.save(on: app.db)
                try await get(app, id: id, token: token, expectedLegacyID: nil, expected: .forbidden)
                #expect(try await put(app, id: id, legacyID: "unauthorized", token: token) == .forbidden)
            }
            try await get(app, id: id, token: nil, expectedLegacyID: nil, expected: .unauthorized)
            #expect(try await put(app, id: id, legacyID: "unauthorized", token: nil) == .unauthorized)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 0)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }

    @Test("Invalid document IDs and invalid or missing user UUIDs are rejected without writes")
    func validation() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app)
            let id = try user.requireID()
            for legacyID in ["", " \n ", ".", "..", "Team/uid", "__reserved__", "a\u{0000}b", String(repeating: "é", count: 751)] {
                #expect(try await put(app, id: id, legacyID: legacyID, token: token) == .badRequest)
            }
            let missingID = UUID()
            #expect(try await put(app, id: missingID, legacyID: "valid-id", token: token) == .notFound)
            try await get(app, id: missingID, token: token, expectedLegacyID: nil, expected: .notFound)
            for method in [HTTPMethod.GET, .PUT] {
                try await app.testing().test(method, "v1/admin/users/invalid/legacy-id", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    try $0.content.encode(UserLegacyIDRequestDTOV1(legacyID: "valid-id"))
                }, afterResponse: { response async throws in #expect(response.status == .badRequest) })
            }
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 0)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }

    @Test("Mapping assignment respects disabled replication and import mode")
    func captureGates() async throws {
        let previousImport = Environment.get("CATALOG_IMPORT_ENABLED")
        defer {
            if let previousImport { setenv("CATALOG_IMPORT_ENABLED", previousImport, 1) }
            else { unsetenv("CATALOG_IMPORT_ENABLED") }
        }
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            setenv("FIREBASE_REPLICATION_ENABLED", "false", 1)
            let disabled = try await fixture.imported(app)
            #expect(try await put(app, id: disabled.requireID(), legacyID: "disabled", token: token) == .ok)
            setenv("FIREBASE_REPLICATION_ENABLED", "true", 1)
            setenv("CATALOG_IMPORT_ENABLED", "true", 1)
            let importing = try await fixture.imported(app)
            #expect(try await put(app, id: importing.requireID(), legacyID: "importing", token: token) == .ok)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 2)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }

    @Test("Concurrent assignments to one Firebase destination leave only one mapping and update")
    func concurrentAssignment() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let first = try await fixture.imported(app)
            let second = try await fixture.imported(app)
            let firstID = try first.requireID()
            let secondID = try second.requireID()
            async let firstResult = put(app, id: firstID, legacyID: "contested", token: token)
            async let secondResult = put(app, id: secondID, legacyID: "contested", token: token)
            let results = try await [firstResult, secondResult]
            #expect(results.filter { $0 == .ok }.count == 1)
            #expect(results.filter { $0 == .conflict }.count == 1)
            let mapping = try #require(try await FirebaseDocumentMapping.query(on: app.db).first())
            let event = try #require(try await ReplicationOutbox.query(on: app.db).first())
            #expect(event.entityID == mapping.entityID)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 1)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
        }
    }

    private func put(_ app: Application, id: UUID, legacyID: String, token: String?) async throws -> HTTPStatus {
        let response = try await app.testing().sendRequest(.PUT, "v1/admin/users/\(id)/legacy-id", beforeRequest: {
            if let token { $0.headers.bearerAuthorization = .init(token: token) }
            try $0.content.encode(UserLegacyIDRequestDTOV1(legacyID: legacyID))
        })
        return response.status
    }

    private func get(_ app: Application, id: UUID, token: String?, expectedLegacyID: String?, expected: HTTPStatus = .ok) async throws {
        try await app.testing().test(.GET, "v1/admin/users/\(id)/legacy-id", beforeRequest: {
            if let token { $0.headers.bearerAuthorization = .init(token: token) }
        }, afterResponse: { response async throws in
            #expect(response.status == expected)
            if expected == .ok {
                let mapping = try response.content.decode(UserLegacyIDResponseDTOV1.self)
                #expect(mapping.id == id)
                #expect(mapping.legacyID == expectedLegacyID)
            }
        })
    }
}
