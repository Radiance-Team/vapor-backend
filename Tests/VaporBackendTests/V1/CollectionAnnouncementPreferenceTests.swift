@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Collection announcement preferences", .serialized)
struct V1CollectionAnnouncementPreferenceTests {
    private let fixture = ImportedUserFixture()

    @Test("Creation returns explicit preferences and defaults omitted or null values to true",
          arguments: [nil, "null", "false", "true"] as [String?])
    func creation(value: String?) async throws {
        try await fixture.withApp { app in
            let (_, token) = try await user(on: app)
            let id = UUID()
            let expected = value != "false"
            try await write(.POST, id: id, value: value, token: token, expectedValue: expected, on: app)
            try await app.testing().test(.GET, "v1/collections/mine", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode([WallpaperCollectionDTOV1].self).first?.shouldSendPublicationNotification == expected)
            })
        }
    }

    @Test("Owners, editors, moderators and administrators can edit and read another collection's preference")
    func authorizedEdits() async throws {
        try await fixture.withApp { app in
            let (owner, ownerToken) = try await user(on: app)
            let (editor, editorToken) = try await user(on: app)
            let (moderator, modToken) = try await user(role: .moderator, on: app)
            let (_, adminToken) = try await fixture.admin(app)
            let id = UUID()
            try await write(.POST, id: id, token: ownerToken, on: app)
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try editor.requireID(),
                                           collectionID: id, permissions: [.edit])
            grant.acceptedAt = .now
            try await grant.create(on: app.db)
            for token in [ownerToken, editorToken, modToken, adminToken] {
                try await write(.PUT, id: id, value: "false", token: token, expectedValue: false, on: app)
                for value in [nil, "null"] as [String?] {
                    try await write(.PUT, id: id, value: value, token: token, expectedValue: false, on: app)
                }
                try await app.testing().test(.GET, "v1/collections/\(id)/manage", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(WallpaperCollectionDTOV1.self).shouldSendPublicationNotification == false)
                })
                try await write(.PUT, id: id, value: "true", token: token, on: app)
            }
            #expect(try await WallpaperCollection.find(id, on: app.db)?.ownerID == owner.id)
            moderator.accessRole = .member
            try await moderator.save(on: app.db)
            try await write(.PUT, id: id, value: "false", token: modToken, status: .forbidden, on: app)
        }
    }

    @Test("Unrelated accounts, unaccepted or revoked editors, and submit-only collaborators cannot update metadata")
    func deniedEdits() async throws {
        try await fixture.withApp { app in
            let (owner, ownerToken) = try await user(on: app)
            let (other, otherToken) = try await user(on: app)
            let id = UUID()
            try await write(.POST, id: id, token: ownerToken, on: app)
            let before = try #require(try await WallpaperCollection.find(id, on: app.db))
            try await write(.PUT, id: id, value: "false", status: .unauthorized, on: app)
            try await write(.PUT, id: id, value: "false", token: otherToken, status: .forbidden, on: app)
            try await app.testing().test(.GET, "v1/collections/\(id)/manage", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: otherToken)
            }, afterResponse: { #expect($0.status == .forbidden) })
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try other.requireID(),
                                           collectionID: id, permissions: [.edit])
            try await grant.create(on: app.db)
            try await write(.PUT, id: id, value: "false", token: otherToken, status: .forbidden, on: app)
            grant.acceptedAt = .now
            grant.revokedAt = .now
            try await grant.save(on: app.db)
            try await write(.PUT, id: id, value: "false", token: otherToken, status: .forbidden, on: app)
            grant.revokedAt = nil
            grant.permissions = [.submit]
            try await grant.save(on: app.db)
            try await write(.PUT, id: id, value: "false", token: otherToken, status: .forbidden, on: app)
            let after = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(after.shouldSendPublicationNotification)
            #expect(after.lastUpdateDate == before.lastUpdateDate)
        }
    }

    @Test("Submission preserves the saved preference for owners and accepted submitters", arguments: [false, true])
    func submission(initial: Bool) async throws {
        try await fixture.withApp { app in
            let (owner, token) = try await user(on: app)
            let (submitter, submitterToken) = try await user(on: app)
            let (_, modToken) = try await user(role: .moderator, on: app)
            let id = UUID()
            try await write(.POST, id: id, value: initial ? "true" : "false", token: token, expectedValue: initial, on: app)
            try await submit(id, token: submitterToken,
                             status: .forbidden, on: app)
            // Moderation alone does not grant another artist's submission permission.
            try await submit(id, token: modToken,
                             status: .forbidden, on: app)
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try submitter.requireID(),
                                           collectionID: id, permissions: [.submit])
            grant.acceptedAt = .now
            try await grant.create(on: app.db)
            for caller in [token, submitterToken] {
                try await submit(id, token: caller, expectedValue: initial, on: app)
                // Submission preserves saved collection metadata.
                try await submit(id, body: "{\"shouldSendPublicationNotification\":\(!initial)}", token: caller,
                                 expectedValue: initial, on: app)
            }
            #expect(try await WallpaperCollection.find(id, on: app.db)?.shouldSendPublicationNotification == initial)
        }
    }

    @Test("Published preference changes roll back metadata and unpublication for owners and moderators",
          arguments: [false, true])
    func published(initial: Bool) async throws {
        try await fixture.withApp { app in
            let (_, ownerToken) = try await user(on: app)
            let (_, modToken) = try await user(role: .moderator, on: app)
            let id = UUID()
            try await write(.POST, id: id, value: initial ? "true" : "false", token: ownerToken, expectedValue: initial, on: app)
            let collection = try #require(try await WallpaperCollection.find(id, on: app.db))
            collection.isApproved = true
            collection.reviewState = .approved
            try await collection.save(on: app.db)
            let timestamp = try await WallpaperCollection.find(id, on: app.db)?.lastUpdateDate
            let events = try await ModerationEvent.query(on: app.db).count()
            let outbox = try await ReplicationOutbox.query(on: app.db).count()
            for token in [ownerToken, modToken] {
                for approved in [nil, "false"] as [String?] {
                    try await write(.PUT, id: id, value: initial ? "false" : "true", approved: approved,
                                    name: "Rejected edit", token: token, status: .conflict, on: app)
                }
                try await submit(id, token: token,
                                 status: token == ownerToken ? .conflict : .forbidden, on: app)
            }
            let saved = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(saved.name == collection.name && saved.isApproved)
            #expect(saved.shouldSendPublicationNotification == initial)
            #expect(saved.lastUpdateDate == timestamp)
            #expect(try await ModerationEvent.query(on: app.db).count() == events)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == outbox)
            // Ordinary moderator edits may echo the same flag or omit it without rearming delivery.
            for value in [nil, "null", initial ? "true" : "false"] as [String?] {
                try await write(.PUT, id: id, value: value, token: modToken, expectedValue: initial, on: app)
            }
            #expect(try await WallpaperCollection.find(id, on: app.db)?.isApproved == true)
        }
    }

    private func user(role: AccessRole = .member, on app: Application) async throws -> (User, String) {
        let user = try await fixture.imported(app, clerkID: "announcement_\(UUID())")
        user.accessRole = role
        try await user.save(on: app.db)
        return (user, try await fixture.key(for: user, on: app))
    }

    private func write(_ method: HTTPMethod, id: UUID, value: String? = nil, approved: String? = nil, name: String = "Collection",
                       token: String? = nil, status: HTTPStatus = .ok, expectedValue: Bool = true,
                       on app: Application) async throws {
        let preference = value.map { ",\"shouldSendPublicationNotification\":\($0)" } ?? ""
        let publication = approved.map { ",\"isApproved\":\($0)" } ?? ""
        let path = method == .POST ? "v1/collections" : "v1/collections/\(id)"
        try await app.testing().test(method, path, beforeRequest: {
            if let token { $0.headers.bearerAuthorization = .init(token: token) }
            $0.headers.contentType = .json
            $0.body = ByteBuffer(string: """
                {"id":"\(id)","name":"\(name)","isExclusive":false,"artists":[]\(preference)\(publication)}
                """)
        }, afterResponse: { response async throws in
            #expect(response.status == status)
            if status == .ok {
                #expect(try response.content.decode(WallpaperCollectionDTOV1.self).shouldSendPublicationNotification == expectedValue)
                #expect(try await WallpaperCollection.find(id, on: app.db)?.shouldSendPublicationNotification == expectedValue)
            }
        })
    }

    private func submit(_ id: UUID, body: String? = nil, token: String, status: HTTPStatus = .ok,
                        expectedValue: Bool = true, on app: Application) async throws {
        try await app.testing().test(.POST, "v1/collections/\(id)/submit", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            if let body {
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: body)
            }
        }, afterResponse: { response async throws in
            #expect(response.status == status)
            if status == .ok {
                #expect(try response.content.decode(WallpaperCollectionDTOV1.self).shouldSendPublicationNotification == expectedValue)
            }
        })
    }
}
