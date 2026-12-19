@testable import VaporBackend
import Fluent
import FluentPostgresDriver
import SQLKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Clerk profile merging", .serialized)
struct V1UserProfileMergeTests {
    private let fixture = ImportedUserFixture()

    @Test("Merge keeps imported metadata and moves authenticated content, grants, keys and uploads")
    func mergeRelationships() async throws {
        try await fixture.withApp { app in
            let (actor, token) = try await fixture.admin(app)
            let target = try await fixture.imported(app)
            let source = try await fixture.imported(app, clerkID: "signup_subject")
            let other = try await fixture.imported(app, clerkID: "other_subject")
            let targetID = try target.requireID()
            let sourceID = try source.requireID()
            let otherID = try other.requireID()
            target.accessRole = .admin
            target.authorizedPublishers = [otherID]
            target.longDescription = "Original biography"
            target.socials.website = "https://original.example"
            target.isVerifiedArtist = true
            try await target.save(on: app.db)
            source.name = "New signup"
            source.accessRole = .moderator
            source.authorizedPublishers = [otherID, targetID]
            try await source.save(on: app.db)
            other.authorizedPublishers = [sourceID, targetID]
            try await other.save(on: app.db)
            let importedKey = try await fixture.key(for: target, on: app)
            let activeKey = try await fixture.key(for: source, on: app)
            let collection = try await collection(owner: sourceID, on: app.db)
            let otherCollection = try await self.collection(owner: otherID, on: app.db)
            let shared = try await wallpaper(owner: sourceID, on: app.db)
            let distinct = try await wallpaper(owner: nil, on: app.db)
            try await collection.$wallpapers.attach(shared, on: app.db)
            try await collection.$wallpapers.attach(distinct, on: app.db)
            try await shared.$artists.attach(target, on: app.db)
            try await shared.$artists.attach(source, on: app.db)
            try await distinct.$artists.attach(source, on: app.db)
            let sent = CollaborationGrant(ownerID: sourceID, inviteeID: otherID,
                                          collectionID: try collection.requireID(), permissions: [.credit])
            sent.acceptedAt = .now
            try await sent.create(on: app.db)
            let received = CollaborationGrant(ownerID: otherID, inviteeID: sourceID,
                                              collectionID: try otherCollection.requireID(), permissions: [.edit])
            try await received.create(on: app.db)
            let revoked = CollaborationGrant(ownerID: otherID, inviteeID: sourceID,
                                             collectionID: try otherCollection.requireID(), permissions: [.submit])
            revoked.acceptedAt = .now
            revoked.revokedAt = .now
            try await revoked.create(on: app.db)
            let asset = UploadAsset(ownerID: sourceID)
            asset.state = .ready
            try await asset.create(on: app.db)
            try await ClerkProfileUpdate(userID: sourceID, image: true).create(on: app.db)
            let collectionBefore = try #require(try await WallpaperCollection.find(collection.id, on: app.db))
            let sharedBefore = try #require(try await Wallpaper.find(shared.id, on: app.db))
            let distinctBefore = try #require(try await Wallpaper.find(distinct.id, on: app.db))
            try await fixture.put(app, userID: targetID, subject: "signup_subject", token: token)

            #expect(try await User.find(sourceID, on: app.db) == nil)
            let merged = try #require(try await User.find(targetID, on: app.db))
            #expect(merged.name == target.name)
            #expect(merged.imageURL == target.imageURL)
            #expect(merged.color == target.color)
            #expect(merged.longDescription == "Original biography")
            #expect(merged.socials.website == "https://original.example")
            #expect(merged.roles == target.roles && merged.isTeamMember && merged.isVerifiedArtist)
            #expect(merged.accessRole == .moderator)
            #expect(merged.authorizedPublishers == [otherID])
            #expect(try await User.find(otherID, on: app.db)?.authorizedPublishers == [targetID])
            let sharedAfter = try #require(try await Wallpaper.find(shared.id, on: app.db))
            #expect(sharedAfter.ownerID == targetID)
            #expect(sharedAfter.createdAt == sharedBefore.createdAt)
            #expect(sharedAfter.lastUpdateDate == sharedBefore.lastUpdateDate)
            let distinctAfter = try #require(try await Wallpaper.find(distinct.id, on: app.db))
            #expect(distinctAfter.ownerID == nil)
            #expect(distinctAfter.createdAt == distinctBefore.createdAt)
            #expect(distinctAfter.lastUpdateDate == distinctBefore.lastUpdateDate)
            let savedCollection = try #require(try await WallpaperCollection.find(collection.id, on: app.db))
            #expect(savedCollection.ownerID == targetID)
            #expect(savedCollection.isApproved)
            #expect(savedCollection.createdAt == collectionBefore.createdAt)
            #expect(savedCollection.lastUpdateDate == collectionBefore.lastUpdateDate)
            #expect(try await WallpaperArtistPivot.query(on: app.db).filter(\.$artist.$id == targetID).count() == 2)
            #expect(try await CollaborationGrant.find(sent.id, on: app.db)?.ownerID == targetID)
            #expect(try await CollaborationGrant.find(sent.id, on: app.db)?.acceptedAt != nil)
            #expect(try await CollaborationGrant.find(received.id, on: app.db)?.inviteeID == targetID)
            #expect(try await CollaborationGrant.find(received.id, on: app.db)?.acceptedAt == nil)
            #expect(try await CollaborationGrant.find(revoked.id, on: app.db)?.revokedAt != nil)
            #expect(try await UploadAsset.find(asset.id, on: app.db)?.ownerID == targetID)
            #expect(try await ClerkProfileUpdate.query(on: app.db).count() == 0)
            let refreshed = try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .collection).all()
            #expect(refreshed.map(\.entityID) == [collection.id!])
            #expect(sharedAfter.lastUpdateDate == sharedBefore.lastUpdateDate)
            #expect(savedCollection.lastUpdateDate == collectionBefore.lastUpdateDate)
            let audit = try #require(try await UserClerkLink.query(on: app.db).first())
            #expect(audit.mergedUserID == sourceID && audit.userID == targetID && audit.actorID == actor.id)
            let req = Request(application: app, on: app.eventLoopGroup.next())
            #expect(try await ClerkProvisioning.resolve(subject: "signup_subject", on: req).id == targetID)
            try await app.testing().test(.GET, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: activeKey)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(UserDTOV1.self).id == targetID)
            })
            try await app.testing().test(.GET, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: importedKey)
            }, afterResponse: { response async throws in #expect(response.status == .unauthorized) })
            unsetenv("CLERK_SECRET_KEY")
            try await fixture.put(app, userID: targetID, subject: "signup_subject", token: token)
            #expect(try await UserClerkLink.query(on: app.db).count() == 1)
            #expect(try await User.find(targetID, on: app.db)?.accessRole == .moderator)
            #expect(try await User.AccessKey.query(on: app.db).filter(\.$user.$id == targetID).count() == 1)
        }
    }

    @Test("Merge failure rolls back identity, relationships, keys, mappings and outbox")
    func rollback() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let target = try await fixture.imported(app)
            let source = try await fixture.imported(app, clerkID: "signup_subject")
            let targetID = try target.requireID()
            let sourceID = try source.requireID()
            _ = try await fixture.key(for: target, on: app)
            _ = try await fixture.key(for: source, on: app)
            let wallpaper = try await wallpaper(owner: sourceID, on: app.db)
            try await wallpaper.$artists.attach(source, on: app.db)
            let mapping = FirebaseDocumentMapping(kind: .user, entityID: sourceID, documentID: "signup")
            try await mapping.create(on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("ALTER TABLE user_clerk_links ADD CONSTRAINT reject_merge CHECK (merged_user_id IS NULL)").run()
            try await fixture.put(app, userID: targetID, subject: "signup_subject", token: token, expected: .conflict)
            #expect(try await User.find(targetID, on: app.db)?.clerkID == nil)
            #expect(try await User.find(sourceID, on: app.db)?.clerkID == "signup_subject")
            #expect(try await Wallpaper.find(wallpaper.id, on: app.db)?.ownerID == sourceID)
            #expect(try await WallpaperArtistPivot.query(on: app.db).filter(\.$artist.$id == sourceID).count() == 1)
            #expect(try await User.AccessKey.query(on: app.db).filter(\.$user.$id == sourceID).count() == 1)
            #expect(try await User.AccessKey.query(on: app.db).filter(\.$user.$id == targetID).count() == 1)
            #expect(try await FirebaseDocumentMapping.find(mapping.id, on: app.db)?.entityID == sourceID)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            #expect(try await UserClerkLink.query(on: app.db).count() == 0)
        }
    }

    @Test("Mapped duplicate is retired or its mapping follows the survivor", arguments: [true, false])
    func firebaseMappings(targetMapped: Bool) async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let target = try await fixture.imported(app)
            let source = try await fixture.imported(app, clerkID: "signup_subject")
            let targetID = try target.requireID()
            let sourceID = try source.requireID()
            try await FirebaseDocumentMapping(kind: .user, entityID: sourceID, documentID: "signup").create(on: app.db)
            if targetMapped {
                try await FirebaseDocumentMapping(kind: .user, entityID: targetID, documentID: "imported").create(on: app.db)
            }
            let receipt = ImportRecord(namespace: "legacy", kind: .user, entityID: sourceID, externalID: "source")
            try await receipt.create(on: app.db)
            try await fixture.put(app, userID: targetID, subject: "signup_subject", token: token)
            #expect(try await FirebaseReplication.documentID(kind: .user, id: targetID, on: app.db)
                    == (targetMapped ? "imported" : "signup"))
            let deletions = try await ReplicationOutbox.query(on: app.db).filter(\.$operation == .delete).all()
            #expect(deletions.count == (targetMapped ? 1 : 0))
            if targetMapped {
                #expect(deletions.first?.deletePaths == ["Team/signup"])
                #expect(deletions.first?.entityID == sourceID)
            }
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$entityID == targetID)
                .filter(\.$operation == .update).count() == 1)
            #expect(try await ImportRecord.find(receipt.id, on: app.db)?.entityID == sourceID)
        }
    }

    @Test("In-flight asset work cannot be merged", arguments: [UploadAsset.State.uploading, .deleting])
    func unsafeMerge(state: UploadAsset.State) async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let target = try await fixture.imported(app)
            let source = try await fixture.imported(app, clerkID: "signup_subject")
            let sourceID = try source.requireID()
            let asset = UploadAsset(ownerID: sourceID)
            asset.state = state
            try await asset.create(on: app.db)
            try await fixture.put(app, userID: target.requireID(), subject: "signup_subject", token: token, expected: .conflict)
            #expect(try await User.find(target.id, on: app.db)?.clerkID == nil)
            #expect(try await User.find(sourceID, on: app.db)?.clerkID == "signup_subject")
        }
    }

    @Test("A previously linked import merges into another imported profile and keeps its audit")
    func mergePreviouslyLinked() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let source = try await fixture.imported(app)
            let target = try await fixture.imported(app)
            let sourceID = try source.requireID()
            let targetID = try target.requireID()
            try await fixture.put(app, userID: sourceID, subject: "linked_subject", token: token)
            let work = try await collection(owner: sourceID, on: app.db)
            try await fixture.put(app, userID: targetID, subject: "linked_subject", token: token, reason: "Duplicate import")
            #expect(try await User.find(sourceID, on: app.db) == nil)
            #expect(try await User.find(targetID, on: app.db)?.clerkID == "linked_subject")
            #expect(try await WallpaperCollection.find(work.id, on: app.db)?.ownerID == targetID)
            #expect(try await UserClerkLink.query(on: app.db).filter(\.$userID == sourceID).count() == 1)
            let audit = try #require(try await UserClerkLink.query(on: app.db).filter(\.$userID == targetID).first())
            #expect(audit.mergedUserID == sourceID && audit.clerkID == "linked_subject")
        }
    }

    @Test("Concurrent merges converge on one imported identity", arguments: [true, false])
    func concurrentMerge(sameTarget: Bool) async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let source = try await fixture.imported(app, clerkID: "signup_subject")
            let sourceID = try source.requireID()
            let first = try await fixture.imported(app)
            let second = sameTarget ? first : try await fixture.imported(app)
            let ids = try [first.requireID(), second.requireID()]
            let results = try await withThrowingTaskGroup(of: HTTPStatus.self) { group in
                for id in ids {
                    group.addTask {
                        let response = try await app.testing().sendRequest(.PUT, "v1/admin/users/\(id)/clerk", beforeRequest: {
                            $0.headers.bearerAuthorization = .init(token: token)
                            try $0.content.encode(UserClerkLinkRequestDTOV1(clerkID: "signup_subject", reason: "Verified owner"))
                        })
                        return response.status
                    }
                }
                var results: [UInt] = []
                for try await status in group { results.append(status.code) }
                return results.sorted()
            }
            #expect(results == (sameTarget ? [200, 200] : [200, 409]))
            #expect(try await User.find(sourceID, on: app.db) == nil)
            #expect(try await User.query(on: app.db).filter(\.$clerkID == "signup_subject").count() == 1)
            #expect(try await UserClerkLink.query(on: app.db).count() == 1)
            let audit = try #require(try await UserClerkLink.query(on: app.db).first())
            #expect(audit.mergedUserID == sourceID && ids.contains(audit.userID))
        }
    }

    private func collection(owner: UUID, on db: any Database) async throws -> WallpaperCollection {
        let value = WallpaperCollection(lastUpdateDate: Date(timeIntervalSince1970: 1_700_000_000),
                                        name: "Existing work", isExclusive: false, aiUse: "none", tags: [], isApproved: true)
        value.ownerID = owner
        try await value.create(on: db)
        return value
    }

    private func wallpaper(owner: UUID?, on db: any Database) async throws -> Wallpaper {
        let image = URL(string: "https://example.com/art.png")!
        let value = Wallpaper(lastUpdateDate: .now, name: "Existing artwork", imageURL: image,
                              proxyImageURL: image, aiUse: "none", tags: [], keywords: [])
        value.ownerID = owner
        try await value.create(on: db)
        return value
    }
}

extension V1UserProfileMergeTests {
    @Test("Administrative updates serialize with merges instead of reporting a lost update",
          arguments: [true, false], ["access", "team", "verified"])
    func concurrentAdminMutation(mergeFirst: Bool, field: String) async throws {
        try await fixture.withApp { app in
            // The blocker, both HTTP requests, and observer need independent DB connections.
            try app.databases.use(.postgres(url: requireTestDatabaseURL(), maxConnectionsPerEventLoop: 4), as: .psql)
            app.databases.reinitialize(.psql)
            let (_, token) = try await fixture.admin(app)
            let target = try await fixture.imported(app)
            let source = try await fixture.imported(app, clerkID: "signup_subject")
            source.accessRole = .admin
            try await source.save(on: app.db)
            let sourceID = try source.requireID()
            let targetID = try target.requireID()
            let entered = AccessMergeSignal()
            let release = AccessMergeSignal()
            let blocker = Task {
                try await app.db.transaction { db in
                    try await DatabaseRows.lock(User.self, id: sourceID, on: db)
                    await entered.open()
                    guard await release.wait() else { throw Abort(.requestTimeout) }
                }
            }
            try #require(await entered.wait())
            let first = Task {
                try await accessMutation(merging: mergeFirst, field: field, sourceID: sourceID, targetID: targetID, token: token, app: app)
            }
            do {
                // Observe the real PostgreSQL wait before starting the opposing request.
                try #require(try await waitForAccessLockWaiters(1, on: app.db))
                let second = Task {
                    try await accessMutation(merging: !mergeFirst, field: field, sourceID: sourceID, targetID: targetID, token: token, app: app)
                }
                do {
                    try #require(try await waitForAccessLockWaiters(2, on: app.db))
                    await release.open()
                    try await blocker.value
                    let firstStatus = try await first.value
                    let secondStatus = try await second.value
                    #expect(firstStatus == .ok)
                    #expect(secondStatus == (mergeFirst ? .conflict : .ok))
                    #expect(try await User.find(sourceID, on: app.db) == nil)
                    let survivor = try #require(try await User.find(targetID, on: app.db))
                    #expect(survivor.accessRole == (mergeFirst || field != "access" ? .admin : .member))
                    #expect(survivor.clerkID == "signup_subject")
                } catch {
                    await release.open()
                    _ = try? await second.value
                    throw error
                }
            } catch {
                await release.open()
                _ = try? await blocker.value
                _ = try? await first.value
                throw error
            }
        }
    }

    private func accessMutation(merging: Bool, field: String, sourceID: UUID, targetID: UUID,
                                token: String, app: Application) async throws -> HTTPStatus {
        let path = merging ? "v1/admin/users/\(targetID)/clerk" : "v1/admin/users/\(sourceID)/\(field)"
        let response = try await app.testing().sendRequest(.PUT, path, beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            if merging {
                try $0.content.encode(UserClerkLinkRequestDTOV1(clerkID: "signup_subject", reason: "Verified owner"))
            } else if field == "access" {
                try $0.content.encode(UserAccessRequestDTOV1(accessRole: .member))
            } else if field == "team" {
                try $0.content.encode(UserTeamRequestDTOV1(isTeamMember: false, roles: [.artist], primaryRole: nil, order: nil))
            } else {
                try $0.content.encode(UserVerifiedArtistRequestDTOV1(isVerifiedArtist: true))
            }
        })
        if !merging, field == "access", response.status == .ok {
            let result = try response.content.decode(UserAccessResponseDTOV1.self)
            #expect(result.id == sourceID && result.accessRole == .member)
        }
        return response.status
    }

    private func waitForAccessLockWaiters(_ count: Int, on db: any Database) async throws -> Bool {
        let sql = try #require(db as? any SQLDatabase)
        for _ in 0..<100 {
            let row = try #require(try await sql.raw("SELECT count(*) AS count FROM pg_stat_activity WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0").first())
            if try row.decode(column: "count", as: Int.self) >= count { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

private actor AccessMergeSignal {
    private var opened = false

    func open() { opened = true }

    func wait() async -> Bool {
        for _ in 0..<200 {
            if opened { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}


extension V1UserProfileMergeTests {
    @Test("Merging an empty signup does not refresh the survivor's existing publications")
    func emptySignupRefreshScope() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            let target = try await fixture.imported(app)
            let source = try await fixture.imported(app, clerkID: "signup_subject")
            for _ in 0..<3 {
                let collection = try await collection(owner: target.requireID(), on: app.db)
                let wall = try await wallpaper(owner: target.requireID(), on: app.db)
                try await wall.$artists.attach(target, on: app.db)
                try await collection.$wallpapers.attach(wall, on: app.db)
            }
            _ = source
            try await fixture.put(app, userID: target.requireID(), subject: "signup_subject", token: token)
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .collection).count() == 0)
        }
    }
}
