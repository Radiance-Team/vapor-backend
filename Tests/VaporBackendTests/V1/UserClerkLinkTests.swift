@testable import VaporBackend
import Fluent
import SQLKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Imported user Clerk linking", .serialized)
struct V1UserClerkLinkTests {
    private let fixture = ImportedUserFixture()

    @Test("Multiple unlinked imports persist, remain public, and cannot authenticate")
    func unlinkedImports() async throws {
        try await fixture.withApp { app in
            let first = try await fixture.imported(app)
            _ = try await fixture.imported(app)
            let id = try first.requireID()
            #expect(try await User.query(on: app.db).filter(\.$clerkID == nil).count() == 2)
            #expect(try await User.find(id, on: app.db)?.clerkID == nil)
            let (_, adminToken) = try await fixture.admin(app)
            try await app.testing().test(.GET, "v1/admin/users/\(id)/clerk", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminToken)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let link = try response.content.decode(UserClerkLinkResponseDTOV1.self)
                #expect(link.id == id)
                #expect(link.clerkID == nil)
            })
            let token = try await fixture.key(for: first, on: app)
            try await app.testing().test(.GET, "v1/users/\(id)") { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(UserDTOV1.self).name == first.name)
                #expect(!response.body.string.contains("clerkID"))
            }
            try await app.testing().test(.GET, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in #expect(response.status == .unauthorized) })
        }
    }

    @Test("Linking preserves imported data and resets dormant credentials and privileges")
    func linkImportedProfile() async throws {
        try await fixture.withApp { app in
            let (actor, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app)
            let id = try user.requireID()
            user.accessRole = .admin
            try await user.save(on: app.db)
            let oldToken = try await fixture.key(for: user, on: app)
            let wallpaper = Wallpaper(lastUpdateDate: .now, name: "Imported work", imageURL: user.imageURL,
                                      proxyImageURL: user.imageURL, aiUse: "none", tags: [], keywords: [])
            try await wallpaper.create(on: app.db)
            try await wallpaper.$artists.attach(user, on: app.db)
            try await fixture.put(app, userID: id, subject: "new_subject", token: token, reason: "  Verified import  ")
            let linked = try #require(try await User.find(id, on: app.db))
            #expect(linked.name == user.name)
            #expect(linked.imageURL == user.imageURL)
            #expect(linked.color == user.color)
            #expect(linked.roles == user.roles)
            #expect(linked.isTeamMember)
            #expect(linked.accessRole == .member)
            #expect(!linked.isAdmin)
            #expect(try await linked.$wallpapers.get(on: app.db).map(\.id) == [wallpaper.id])
            #expect(try await Wallpaper.find(wallpaper.id, on: app.db)?.ownerID == nil)
            #expect(try await User.AccessKey.query(on: app.db).filter(\.$user.$id == id).count() == 0)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            #expect(try await ClerkProfileUpdate.query(on: app.db).count() == 0)
            let req = Request(application: app, on: app.eventLoopGroup.next())
            let resolved = try await ClerkProvisioning.resolve(subject: "new_subject", on: req)
            #expect(resolved.id == id)
            #expect(try await User.query(on: app.db).count() == 2)
            try await app.testing().test(.GET, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: oldToken)
            }, afterResponse: { response async throws in #expect(response.status == .unauthorized) })
            try await app.testing().test(.GET, "v1/admin/users/\(id)/clerk/history", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let audit = try #require(response.content.decode(Page<UserClerkLinkDTOV1>.self).items.first)
                #expect(audit.userID == id)
                #expect(audit.actorID == actor.id)
                #expect(audit.clerkID == "new_subject")
                #expect(audit.reason == "Verified import")
            })
        }
    }

    @Test("Retrying a link preserves new credentials and subsequently granted access")
    func idempotentLink() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let linked = try await fixture.imported(app)
            let id = try linked.requireID()
            try await fixture.put(app, userID: id, subject: "new_subject", token: token)
            // Reload to avoid saving the stale, unlinked model over the new identity.
            let current = try #require(try await User.find(id, on: app.db))
            // Retries must not remove new credentials or demote access granted after linking.
            let newToken = try await fixture.key(for: current, on: app)
            current.accessRole = .moderator
            try await current.save(on: app.db)
            unsetenv("CLERK_SECRET_KEY")
            try await fixture.put(app, userID: id, subject: "new_subject", token: token)
            #expect(try await User.find(id, on: app.db)?.accessRole == .moderator)
            #expect(try await UserClerkLink.query(on: app.db).count() == 1)
            try await app.testing().test(.GET, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: newToken)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(UserDTOV1.self).id == id)
            })
        }
    }

    @Test("Only administrators may inspect or change identity links")
    func permissions() async throws {
        try await fixture.withApp { app in
            let user = try await fixture.imported(app)
            let id = try user.requireID()
            let caller = try await fixture.imported(app, clerkID: "member_subject")
            let token = try await fixture.key(for: caller, on: app)
            for role in [AccessRole.member, .moderator] {
                caller.accessRole = role
                try await caller.save(on: app.db)
                for path in ["v1/admin/users/\(id)/clerk", "v1/admin/users/\(id)/clerk/history"] {
                    try await app.testing().test(.GET, path, beforeRequest: {
                        $0.headers.bearerAuthorization = .init(token: token)
                    }, afterResponse: { response async throws in #expect(response.status == .forbidden) })
                }
                try await fixture.put(app, userID: id, subject: "new_subject", token: token, expected: .forbidden)
            }
            try await app.testing().test(.PUT, "v1/admin/users/\(id)/clerk") { response async throws in
                #expect(response.status == .unauthorized)
            }
            #expect(try await User.find(id, on: app.db)?.clerkID == nil)
            #expect(try await UserClerkLink.query(on: app.db).count() == 0)
        }
    }

    @Test("Malformed requests, unknown profiles and existing links do not mutate accounts")
    func rejectedRequests() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app)
            let id = try user.requireID()
            for subject in ["", " ", "user with spaces", "user\n", String(repeating: "a", count: 256)] {
                try await fixture.put(app, userID: id, subject: subject, token: token, expected: .badRequest)
            }
            for reason in ["", " \n", String(repeating: "a", count: 4001)] {
                try await fixture.put(app, userID: id, subject: "new_subject", token: token, reason: reason, expected: .badRequest)
            }
            try await fixture.put(app, userID: UUID(), subject: "new_subject", token: token, expected: .notFound)
            try await app.testing().test(.PUT, "v1/admin/users/not-a-uuid/clerk", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in #expect(response.status == .badRequest) })
            for body in ["{}", "{\"clerkID\":null,\"reason\":\"Verified\"}", "{\"clerkID\":42,\"reason\":\"Verified\"}"] {
                try await app.testing().test(.PUT, "v1/admin/users/\(id)/clerk", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    $0.headers.contentType = .json
                    $0.body = ByteBuffer(string: body)
                }, afterResponse: { response async throws in #expect(response.status == .badRequest) })
            }
            let claimed = try await fixture.imported(app, clerkID: "claimed_subject")
            try await fixture.put(app, userID: claimed.requireID(), subject: "new_subject", token: token, expected: .conflict)
            unsetenv("CLERK_SECRET_KEY")
            try await fixture.put(app, userID: id, subject: "new_subject", token: token, expected: .serviceUnavailable)
            #expect(try await User.find(id, on: app.db)?.clerkID == nil)
            #expect(try await User.find(claimed.id, on: app.db)?.clerkID == "claimed_subject")
            #expect(try await UserClerkLink.query(on: app.db).count() == 0)
        }
    }

    @Test("A first login during Clerk verification is merged into the imported profile")
    func provisioningRace() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app)
            let id = try user.requireID()
            _ = try await fixture.key(for: user, on: app)
            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                    let response = try await ImportedUserFixture.clerkResponse(request)
                    let identity = try response.content.decode(ClerkProvisioning.ClerkUser.self)
                    _ = try await ClerkProvisioning.provision(identity, on: app.db)
                    return response
                }
            }
            try await fixture.put(app, userID: id, subject: "new_subject", token: token)
            #expect(try await User.find(id, on: app.db)?.clerkID == "new_subject")
            let provisioned = try #require(try await User.query(on: app.db).filter(\.$clerkID == "new_subject").first())
            #expect(provisioned.id == id)
            #expect(try await User.AccessKey.query(on: app.db).filter(\.$user.$id == id).count() == 0)
            #expect(try await UserClerkLink.query(on: app.db).count() == 1)
        }
    }

    @Test("Audit insertion failure rolls back the link, role reset and key revocation")
    func auditRollback() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app)
            let id = try user.requireID()
            user.accessRole = .admin
            try await user.save(on: app.db)
            _ = try await fixture.key(for: user, on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("ALTER TABLE user_clerk_links ADD CONSTRAINT reject_test_audit CHECK (reason <> 'reject audit')").run()
            try await fixture.put(app, userID: id, subject: "new_subject", token: token, reason: "reject audit", expected: .conflict)
            let saved = try #require(try await User.find(id, on: app.db))
            #expect(saved.clerkID == nil)
            #expect(saved.accessRole == .admin)
            #expect(try await User.AccessKey.query(on: app.db).filter(\.$user.$id == id).count() == 1)
            #expect(try await UserClerkLink.query(on: app.db).count() == 0)
        }
    }

    @Test("Failed Clerk verification leaves the profile, credentials and audit untouched",
          arguments: [HTTPStatus.notFound, .tooManyRequests, .internalServerError])
    func upstreamFailure(status: HTTPStatus) async throws {
        try await fixture.withApp(respond: { _ in
            ClientResponse(status: status, body: ByteBuffer(string: "private upstream details"))
        }, test: { app in
            let (_, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app)
            _ = try await fixture.key(for: user, on: app)
            let expected: HTTPStatus = status == .notFound ? .badRequest : .serviceUnavailable
            try await fixture.put(app, userID: user.requireID(), subject: "new_subject", token: token, expected: expected)
            #expect(try await User.find(user.id, on: app.db)?.clerkID == nil)
            #expect(try await User.AccessKey.query(on: app.db).filter(\.$user.$id == user.requireID()).count() == 1)
            #expect(try await UserClerkLink.query(on: app.db).count() == 0)
        })
    }

    @Test("Legacy empty Clerk IDs can be linked and the audit survives account deletion")
    func legacyEmptyLink() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let user = try await fixture.imported(app, clerkID: "")
            let id = try user.requireID()
            try await fixture.put(app, userID: id, subject: "user/opaque", token: token)
            try await user.delete(on: app.db)
            #expect(try await UserClerkLink.query(on: app.db).filter(\.$userID == id).count() == 1)
            try await app.testing().test(.GET, "v1/admin/users/\(id)/clerk/history", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(Page<UserClerkLinkDTOV1>.self).items.count == 1)
            })
        }
    }

    @Test("Concurrent links preserve a single profile per Clerk identity", arguments: ["same-link", "same-user", "same-subject"])
    func concurrentLinks(scenario: String) async throws {
        let barrier = LinkVerificationBarrier()
        try await fixture.withApp(respond: { request in
            try await barrier.arrive()
            return try await ImportedUserFixture.clerkResponse(request)
        }, test: { app in
            let (_, token) = try await fixture.admin(app)
            let first = try await fixture.imported(app)
            let second = scenario == "same-subject" ? try await fixture.imported(app) : first
            let firstID = try first.requireID()
            let secondID = try second.requireID()
            let subjects = scenario == "same-user" ? ["subject_one", "subject_two"] : ["subject_one", "subject_one"]
            let statuses = try await withThrowingTaskGroup(of: HTTPStatus.self) { group in
                for (id, subject) in zip([firstID, secondID], subjects) {
                    group.addTask {
                        let response = try await app.testing().sendRequest(.PUT, "v1/admin/users/\(id)/clerk", beforeRequest: {
                            $0.headers.bearerAuthorization = .init(token: token)
                            try $0.content.encode(UserClerkLinkRequestDTOV1(clerkID: subject, reason: "Verified import"))
                        })
                        return response.status
                    }
                }
                var result: [HTTPStatus] = []
                for try await status in group { result.append(status) }
                return result
            }
            let expected: [UInt] = scenario == "same-user" ? [200, 409] : [200, 200]
            #expect(statuses.map(\.code).sorted() == expected)
            let linkedProfiles = try await User.query(on: app.db).filter(\.$clerkID ~~ subjects).all()
            #expect(linkedProfiles.count == 1)
            let audits = try await UserClerkLink.query(on: app.db).all()
            if scenario == "same-subject" {
                #expect(audits.count == 2)
                let survivingID = try #require(linkedProfiles.first?.id)
                #expect([firstID, secondID].contains(survivingID))
                let mergedID = survivingID == firstID ? secondID : firstID
                #expect(try await User.find(mergedID, on: app.db) == nil)
                #expect(audits.contains { $0.userID == mergedID && $0.clerkID == subjects[0] && $0.mergedUserID == nil })
                #expect(audits.contains { $0.userID == survivingID && $0.clerkID == subjects[0] && $0.mergedUserID == mergedID })
            } else {
                #expect(audits.count == 1)
            }
        })
    }
}

/// Both requests must finish their initial checks before either can update PostgreSQL.
private actor LinkVerificationBarrier {
    private var arrivals = 0

    func arrive() async throws {
        arrivals += 1
        for _ in 0..<200 {
            if arrivals >= 2 { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Abort(.requestTimeout)
    }
}
