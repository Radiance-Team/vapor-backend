@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Backend identity integration", .serialized)
struct V1IdentityIntegrationTests {

    private func user(_ app: Application, name: String, role: AccessRole = .member) async throws -> (User, String) {
        let user = User(clerkID: "test_" + UUID().uuidString, name: name, imageURL: URL(string: "https://example.com/a.png")!, color: "primary", isTeamMember: true)
        user.accessRole = role
        try await user.save(on: app.db)
        let raw = "sk_" + UUID().uuidString
        let key = try User.AccessKey(name: "Test", key: raw)
        key.$user.id = try user.requireID()
        try await key.save(on: app.db)
        return (user, raw)
    }

    @Test("Legacy ownership recovery is explicit, audited and cannot take over owned work")
    func legacyOwnershipRecovery() async throws {
        try await withBackendApp { app in
            let (owner, memberKey) = try await user(app, name: "Owner")
            let (admin, adminKey) = try await user(app, name: "Administrator", role: .admin)
            let legacy = WallpaperCollection(lastUpdateDate: Date(timeIntervalSince1970: 100), name: "Legacy", isExclusive: false, aiUse: "none", tags: [], isApproved: true)
            try await legacy.save(on: app.db)
            let persistedBefore = try #require(try await WallpaperCollection.find(legacy.id, on: app.db))
            let originalDate = persistedBefore.lastUpdateDate
            let path = "v1/admin/ownership/collection/\(try legacy.requireID())"
            let payload = OwnershipRecoveryRequestDTOV1(ownerID: try owner.requireID(), reason: "Verified historical ownership")
            try await app.testing().test(.POST, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: memberKey)
                try $0.content.encode(payload)
            }, afterResponse: { response in #expect(response.status == .forbidden) })
            try await app.testing().test(.POST, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminKey)
                try $0.content.encode(payload)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let audit = try response.content.decode(OwnershipAssignmentDTOV1.self)
                #expect(audit.resourceKind == .collection)
                #expect(audit.ownerID == owner.id)
                #expect(audit.actorID == admin.id)
            })
            let unlinked = User(name: "Imported artist", imageURL: URL(string: "https://example.com/a.png")!, color: "primary")
            try await unlinked.save(on: app.db)
            let unowned = WallpaperCollection(lastUpdateDate: .now, name: "Unclaimed", isExclusive: false, aiUse: "none", tags: [])
            try await unowned.save(on: app.db)
            let unownedWallpaper = Wallpaper(lastUpdateDate: .now, name: "Unclaimed artwork",
                                             imageURL: URL(string: "https://example.com/art.jpg")!,
                                             proxyImageURL: URL(string: "https://example.com/art.jpg")!,
                                             aiUse: "none", tags: [], keywords: [])
            try await unownedWallpaper.save(on: app.db)
            try await unowned.$wallpapers.attach(unownedWallpaper, on: app.db)
            let secondWallpaper = Wallpaper(lastUpdateDate: .now, name: "Zebra artwork",
                                            imageURL: URL(string: "https://example.com/zebra.jpg")!,
                                            proxyImageURL: URL(string: "https://example.com/zebra.jpg")!,
                                            aiUse: "none", tags: [], keywords: [])
            try await secondWallpaper.save(on: app.db)
            try await unowned.$wallpapers.attach(secondWallpaper, on: app.db)
            let unownedID = try unowned.requireID()
            let wallpaperID = try unownedWallpaper.requireID()
            let ownerID = try owner.requireID()
            let adminID = try admin.requireID()
            let unlinkedID = try unlinked.requireID()
            let legacyID = try legacy.requireID()
            try await app.testing().test(.GET, "v1/admin/ownership/options", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: memberKey)
            }, afterResponse: { response in #expect(response.status == .forbidden) })
            try await app.testing().test(.GET, "v1/admin/ownership/options", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminKey)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let options = try response.content.decode(OwnershipRecoveryOptionsDTOV1.self)
                #expect(options.collections.contains {
                    $0.id == unownedID && $0.name == "Unclaimed"
                        && $0.imageURL?.absoluteString == "https://example.com/art.jpg"
                        && $0.imageURLs?.map(\.absoluteString) == ["https://example.com/art.jpg", "https://example.com/zebra.jpg"]
                })
                #expect(!options.collections.contains { $0.id == legacyID })
                #expect(options.wallpapers.contains {
                    $0.id == wallpaperID && $0.imageURL?.absoluteString == "https://example.com/art.jpg"
                })
                #expect(options.owners.contains {
                    $0.id == ownerID && $0.imageURL?.absoluteString == "https://example.com/a.png"
                })
                #expect(options.owners.contains { $0.id == adminID })
                #expect(!options.owners.contains { $0.id == unlinkedID })
                #expect(options.collectionOwners.contains { $0.id == unlinkedID })
            })
            for clerkID in [nil, ""] as [String?] {
                unlinked.clerkID = clerkID
                try await unlinked.save(on: app.db)
                try await app.testing().test(.POST, "v1/admin/ownership/wallpaper/\(unownedWallpaper.requireID())", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: adminKey)
                    try $0.content.encode(OwnershipRecoveryRequestDTOV1(ownerID: try unlinked.requireID(), reason: "Unlinked owner"))
                }, afterResponse: { response in #expect(response.status == .conflict) })
            }
            #expect(try await WallpaperCollection.find(unowned.id, on: app.db)?.ownerID == nil)
            let updated = try #require(try await WallpaperCollection.find(legacy.id, on: app.db))
            #expect(updated.ownerID == owner.id)
            #expect(updated.isApproved)
            #expect(try #require(updated.lastUpdateDate) > #require(originalDate))
            try await app.testing().test(.POST, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminKey)
                try $0.content.encode(OwnershipRecoveryRequestDTOV1(ownerID: try admin.requireID(), reason: "Attempt takeover"))
            }, afterResponse: { response in #expect(response.status == .conflict) })
            #expect(try await OwnershipAssignment.query(on: app.db).count() == 1)
            try await verifyOwnershipHistory(app, adminKey: adminKey, payload: payload,
                                             collectionID: unownedID, wallpaperID: wallpaperID)
        }
    }

    @Test("Concurrent recovery for the same owner commits only one audit")
    func concurrentOwnershipRecovery() async throws {
        try await withBackendApp { app in
            let (owner, _) = try await user(app, name: "Owner")
            let (_, adminToken) = try await user(app, name: "Admin", role: .admin)
            let collection = WallpaperCollection(lastUpdateDate: Date(timeIntervalSince1970: 100), name: "Unclaimed", isExclusive: false, aiUse: "none", tags: [])
            try await collection.save(on: app.db)
            let ownerID = try owner.requireID()
            let collectionID = try collection.requireID()
            let originalDate = try #require(try await WallpaperCollection.find(collectionID, on: app.db)).lastUpdateDate
            let statuses = try await withThrowingTaskGroup(of: HTTPStatus.self) { group in
                for attempt in 0..<2 {
                    group.addTask {
                        let response = try await app.testing().sendRequest(.POST, "v1/admin/ownership/collection/\(collectionID)", beforeRequest: {
                            $0.headers.bearerAuthorization = .init(token: adminToken)
                            try $0.content.encode(OwnershipRecoveryRequestDTOV1(ownerID: ownerID, reason: "Attempt \(attempt)"))
                        })
                        return response.status
                    }
                }
                var statuses: [HTTPStatus] = []
                for try await status in group { statuses.append(status) }
                return statuses
            }
            #expect(statuses.filter { $0 == .ok }.count == 1)
            #expect(statuses.filter { $0 == .conflict }.count == 1)
            #expect(try await OwnershipAssignment.query(on: app.db).count() == 1)
            let saved = try #require(try await WallpaperCollection.find(collectionID, on: app.db))
            #expect(saved.ownerID == ownerID)
            #expect(try #require(saved.lastUpdateDate) > #require(originalDate))
        }
    }

    @Test("Account deletion rechecks ownership assigned during image cleanup")
    func deletionAndOwnershipRecovery() async throws {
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
            let (owner, ownerKey) = try await user(app, name: "Departing owner")
            let (_, adminKey) = try await user(app, name: "Administrator", role: .admin)
            let asset = UploadAsset(ownerID: try owner.requireID())
            asset.state = .ready
            try await asset.create(on: app.db)
            owner.imageURL = URL(string: "https://imagedelivery.net/test/\(asset.providerID)/public")!
            try await owner.save(on: app.db)
            let ownerID = try owner.requireID()
            let legacy = WallpaperCollection(lastUpdateDate: .now, name: "Legacy", isExclusive: false, aiUse: "none", tags: [])
            try await legacy.save(on: app.db)
            let path = "v1/admin/ownership/collection/\(try legacy.requireID())"
            let cleanup = IdentityCleanupObservation()
            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { request in
                    #expect(request.method == .DELETE)
                    // The account still exists during provider cleanup, so final deletion must recheck newly assigned work.
                    #expect(try await User.find(ownerID, on: app.db) != nil)
                    try await app.testing().test(.POST, path, beforeRequest: {
                        $0.headers.bearerAuthorization = .init(token: adminKey)
                        try $0.content.encode(OwnershipRecoveryRequestDTOV1(ownerID: ownerID, reason: "Concurrent recovery"))
                    }, afterResponse: { response in #expect(response.status == .ok) })
                    await cleanup.record()
                    return ClientResponse(status: .ok, headers: ["Content-Type": "application/json"], body: ByteBuffer(string: "{\"success\":true}"))
                }
            }
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: ownerKey)
            }, afterResponse: { response in #expect(response.status == .conflict) })
            #expect(await cleanup.called)
            #expect(try await User.find(ownerID, on: app.db) != nil)
            #expect(try await WallpaperCollection.find(legacy.id, on: app.db)?.ownerID == ownerID)
            #expect(try await OwnershipAssignment.query(on: app.db).count() == 1)
            let assigned = try #require(try await WallpaperCollection.find(legacy.id, on: app.db))
            assigned.ownerID = nil
            try await assigned.save(on: app.db)
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: ownerKey)
            }, afterResponse: { response in #expect(response.status == .noContent) })
            #expect(try await User.find(ownerID, on: app.db) == nil)
        }
    }

    @Test("Resource ownership restricts deletion even outside the account endpoint")
    func ownerForeignKeys() async throws {
        try await withBackendApp { app in
            let (owner, key) = try await user(app, name: "Owner")
            let collection = WallpaperCollection(lastUpdateDate: .now, name: "Owned", isExclusive: false, aiUse: "none", tags: [])
            collection.ownerID = try owner.requireID()
            try await collection.save(on: app.db)
            await #expect(throws: (any Error).self) { try await owner.delete(on: app.db) }
            try await app.testing().test(.DELETE, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: key)
            }, afterResponse: { response in #expect(response.status == .conflict) })
            collection.ownerID = nil
            try await collection.save(on: app.db)
            let wallpaper = Wallpaper(lastUpdateDate: .now, name: "Owned", imageURL: URL(string: "https://example.com/a.png")!,
                                      proxyImageURL: URL(string: "https://example.com/b.png")!, aiUse: "none", tags: [], keywords: [])
            wallpaper.ownerID = try owner.requireID()
            try await wallpaper.save(on: app.db)
            await #expect(throws: (any Error).self) { try await owner.delete(on: app.db) }
            #expect(try await User.find(owner.id, on: app.db) != nil)
        }
    }

    @Test("Concurrent credit insertion cannot be silently cascaded by account deletion")
    func deletionAndNewCredit() async throws {
        try await withBackendApp { app in
            let (artist, token) = try await user(app, name: "Artist")
            let artistID = try artist.requireID()
            let wallpaper = Wallpaper(name: "Shared", imageURL: URL(string: "https://example.com/a.png")!,
                                      proxyImageURL: URL(string: "https://example.com/b.png")!, aiUse: "none", tags: [], keywords: [])
            try await wallpaper.create(on: app.db)
            let outcomes = try await withThrowingTaskGroup(of: (String, Bool).self) { group in
                group.addTask {
                    let response = try await app.testing().sendRequest(.DELETE, "v1/me", beforeRequest: {
                        $0.headers.bearerAuthorization = .init(token: token)
                    })
                    #expect([HTTPStatus.noContent, .conflict].contains(response.status))
                    return ("deleted", response.status == .noContent)
                }
                group.addTask {
                    do {
                        let pivot = WallpaperArtistPivot()
                        pivot.$artist.id = artistID
                        pivot.$wallpaper.id = try wallpaper.requireID()
                        try await pivot.create(on: app.db)
                        return ("credited", true)
                    } catch let error as any DatabaseError where error.isConstraintFailure {
                        return ("credited", false)
                    }
                }
                var results: [String: Bool] = [:]
                for try await (operation, succeeded) in group { results[operation] = succeeded }
                return results
            }
            #expect(outcomes["deleted"] != outcomes["credited"])
            #expect((try await User.find(artistID, on: app.db) != nil) == outcomes["credited"])
            #expect((try await WallpaperArtistPivot.query(on: app.db).filter(\.$artist.$id == artistID).count() == 1) == outcomes["credited"])
        }
    }

    @Test("Concurrent account deletions preserve both legacy publisher removals")
    func concurrentPublisherCleanup() async throws {
        try await withBackendApp { app in
            let (first, firstToken) = try await user(app, name: "First")
            let (second, secondToken) = try await user(app, name: "Second")
            let (publisher, _) = try await user(app, name: "Publisher")
            publisher.authorizedPublishers = [try first.requireID(), try second.requireID()]
            try await publisher.save(on: app.db)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for token in [firstToken, secondToken] {
                    group.addTask {
                        try await app.testing().test(.DELETE, "v1/me", beforeRequest: {
                            $0.headers.bearerAuthorization = .init(token: token)
                        }, afterResponse: { #expect($0.status == .noContent) })
                    }
                }
                try await group.waitForAll()
            }
            let remaining = try #require(try await User.find(publisher.id, on: app.db))
            #expect(remaining.authorizedPublishers.isEmpty)
            #expect(try await User.find(first.id, on: app.db) == nil)
            #expect(try await User.find(second.id, on: app.db) == nil)
        }
    }

    @Test("Invitations require acceptance, are collection scoped and revoke permanently")
    func collaborationLifecycle() async throws {
        try await withBackendApp { app in
            let (owner, ownerKey) = try await user(app, name: "Owner")
            let (invitee, inviteeKey) = try await user(app, name: "Invitee")
            let collection = WallpaperCollection(lastUpdateDate: Date(), name: "Draft", isExclusive: false, aiUse: "none", tags: [])
            collection.ownerID = try owner.requireID()
            try await collection.save(on: app.db)
            let ownerID = try owner.requireID()
            let inviteeID = try invitee.requireID()
            let collectionID = try collection.requireID()
            let grant = CollaborationGrant(ownerID: ownerID, inviteeID: inviteeID, collectionID: collectionID, permissions: [.edit])
            try await grant.save(on: app.db)
            #expect(try await !CollaborationAccess.canEdit(userID: inviteeID, collectionID: collectionID, on: app.db))
            let acceptPath = "v1/me/collaborations/\(try grant.requireID())/accept"
            try await app.testing().test(.POST, acceptPath, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: ownerKey)
            }, afterResponse: { response in #expect(response.status == .forbidden) })
            try await app.testing().test(.POST, acceptPath, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: inviteeKey)
            }, afterResponse: { response in #expect(response.status == .ok) })
            #expect(try await CollaborationAccess.canEdit(userID: inviteeID, collectionID: collectionID, on: app.db))
            #expect(try await !CollaborationAccess.canSubmit(userID: inviteeID, collectionID: collectionID, on: app.db))
            #expect(try await !CollaborationAccess.canCredit(artistID: inviteeID, collectionID: collectionID, on: app.db))
            let credit = CollaborationGrant(ownerID: ownerID, inviteeID: inviteeID, collectionID: collectionID, permissions: [.credit])
            try await credit.save(on: app.db)
            #expect(try await !CollaborationAccess.canCredit(artistID: inviteeID, collectionID: collectionID, on: app.db))
            try await app.testing().test(.POST, "v1/me/collaborations/\(credit.requireID())/accept", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: inviteeKey)
            }, afterResponse: { response in #expect(response.status == .ok) })
            #expect(try await CollaborationAccess.canCredit(artistID: inviteeID, collectionID: collectionID, on: app.db))
            collection.ownerID = inviteeID
            try await collection.save(on: app.db)
            #expect(try await !CollaborationAccess.canCredit(artistID: inviteeID, collectionID: collectionID, on: app.db))
            collection.ownerID = ownerID
            try await collection.save(on: app.db)
            try await app.testing().test(.DELETE, "v1/me/collaborations/\(credit.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: inviteeKey)
            }, afterResponse: { response in #expect(response.status == .noContent) })
            #expect(try await !CollaborationAccess.canCredit(artistID: inviteeID, collectionID: collectionID, on: app.db))
            #expect(try await !CollaborationAccess.canEdit(userID: inviteeID, collectionID: UUID(), on: app.db))
            try await app.testing().test(.DELETE, "v1/me/collaborations/\(grant.requireID())", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: ownerKey)
            }, afterResponse: { response in #expect(response.status == .noContent) })
            #expect(try await !CollaborationAccess.canEdit(userID: inviteeID, collectionID: collectionID, on: app.db))
            try await app.testing().test(.POST, acceptPath, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: inviteeKey)
            }, afterResponse: { response in #expect(response.status == .conflict) })
        }
    }

}

extension V1IdentityIntegrationTests {
    @Test("Owners can edit invitation roles without overwriting stale changes")
    func collaborationRoleUpdate() async throws {
        try await withBackendApp { app in
            let (owner, ownerKey) = try await user(app, name: "Owner")
            let (invitee, inviteeKey) = try await user(app, name: "Invitee")
            let collection = WallpaperCollection(lastUpdateDate: Date(), name: "Test collection", isExclusive: false, aiUse: "none", tags: [])
            collection.ownerID = try owner.requireID()
            try await collection.save(on: app.db)
            let grant = CollaborationGrant(ownerID: try owner.requireID(), inviteeID: try invitee.requireID(),
                                           collectionID: try collection.requireID(), permissions: [.edit])
            try await grant.save(on: app.db)
            let path = "v1/me/collaborations/\(try grant.requireID())"
            try await app.testing().test(.GET, "v1/me/collaborations", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: inviteeKey)
            }, afterResponse: { response async throws in
                let grants = try response.content.decode([CollaborationGrantDTOV1].self)
                #expect(grants.first?.collectionName == "Test collection")
            })
            try await app.testing().test(.PUT, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: inviteeKey)
                try $0.content.encode(CollaborationRoleUpdateDTOV1(permissions: [.credit], previousPermissions: [.edit]))
            }, afterResponse: { response in #expect(response.status == .forbidden) })
            try await app.testing().test(.POST, "\(path)/accept", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: inviteeKey)
            }, afterResponse: { response in #expect(response.status == .ok) })
            try await app.testing().test(.PUT, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: ownerKey)
                try $0.content.encode(CollaborationRoleUpdateDTOV1(permissions: [.edit, .submit], previousPermissions: [.edit]))
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let updated = try response.content.decode(CollaborationGrantDTOV1.self)
                #expect(updated.acceptedAt == nil)
                #expect(Set(updated.permissions.map(\.rawValue)) == Set(["edit", "submit"]))
            })
            #expect(try await !CollaborationAccess.canEdit(userID: invitee.requireID(), collectionID: collection.requireID(), on: app.db))
            try await app.testing().test(.PUT, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: ownerKey)
                try $0.content.encode(CollaborationRoleUpdateDTOV1(permissions: [.credit], previousPermissions: [.edit]))
            }, afterResponse: { response in #expect(response.status == .conflict) })
            try await app.testing().test(.POST, "\(path)/accept", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: inviteeKey)
            }, afterResponse: { response in #expect(response.status == .ok) })
            try await app.testing().test(.PUT, path, beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: ownerKey)
                try $0.content.encode(CollaborationRoleUpdateDTOV1(permissions: [.edit], previousPermissions: [.edit, .submit]))
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(CollaborationGrantDTOV1.self).acceptedAt != nil)
            })
        }
    }
}

private func verifyOwnershipHistory(_ app: Application, adminKey: String,
                                    payload: OwnershipRecoveryRequestDTOV1,
                                    collectionID: UUID, wallpaperID: UUID) async throws {
    for (kind, id) in [("wallpaper", wallpaperID), ("collection", collectionID)] {
        try await app.testing().test(.POST, "v1/admin/ownership/\(kind)/\(id)", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: adminKey)
            try $0.content.encode(payload)
        }, afterResponse: { response in #expect(response.status == .ok) })
    }
    try await app.testing().test(.GET, "v1/admin/ownership", beforeRequest: {
        $0.headers.bearerAuthorization = .init(token: adminKey)
    }, afterResponse: { response async throws in
        #expect(response.status == .ok)
        let audit = try response.content.decode(Page<OwnershipAssignmentDTOV1>.self).items
        #expect(audit.count == 3)
        let collection = try #require(audit.first { $0.resourceID == collectionID })
        #expect(collection.resourceKind == .collection)
        #expect(collection.resourceName == "Unclaimed")
        #expect(collection.resourceImageURL?.absoluteString == "https://example.com/art.jpg")
        #expect(collection.ownerName == "Owner")
        #expect(collection.ownerImageURL?.absoluteString == "https://example.com/a.png")
        #expect(collection.actorName == "Administrator")
        let wallpaper = try #require(audit.first { $0.resourceID == wallpaperID })
        #expect(wallpaper.resourceKind == .wallpaper)
        #expect(wallpaper.resourceName == "Unclaimed artwork")
        #expect(wallpaper.resourceImageURL?.absoluteString == "https://example.com/art.jpg")
    })
}

private actor IdentityCleanupObservation {
    var called = false
    func record() { called = true }
}

extension V1IdentityIntegrationTests {
    @Test("Collection recovery accepts profiles without Clerk and records their backend identity")
    func unlinkedCollectionOwnership() async throws {
        try await withBackendApp { app in
            let (admin, adminKey) = try await user(app, name: "Administrator", role: .admin)
            let (_, memberKey) = try await user(app, name: "Member")
            for clerkID in [nil, ""] as [String?] {
                let owner = User(clerkID: clerkID, name: "Imported artist",
                                 imageURL: URL(string: "https://example.com/a.png")!, color: "primary")
                try await owner.save(on: app.db)
                let collection = WallpaperCollection(lastUpdateDate: Date(timeIntervalSince1970: 100),
                                                     name: "Imported collection", isExclusive: false,
                                                     aiUse: "none", tags: [], isApproved: true)
                try await collection.save(on: app.db)
                let originalDate = try #require(try await WallpaperCollection.find(collection.id, on: app.db)).lastUpdateDate
                let ownerID = try owner.requireID()
                let collectionID = try collection.requireID()
                let path = "v1/admin/ownership/collection/\(collectionID)"
                let payload = OwnershipRecoveryRequestDTOV1(ownerID: ownerID, reason: " Verified import mapping ")
                try await app.testing().test(.GET, "v1/admin/ownership/options", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: adminKey)
                }, afterResponse: { response async throws in
                    let options = try response.content.decode(OwnershipRecoveryOptionsDTOV1.self)
                    #expect(options.collectionOwners.contains { $0.id == ownerID })
                    #expect(!options.owners.contains { $0.id == ownerID })
                })
                try await app.testing().test(.POST, path, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: memberKey)
                    try $0.content.encode(payload)
                }, afterResponse: { response in #expect(response.status == .forbidden) })
                try await app.testing().test(.POST, path, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: adminKey)
                    try $0.content.encode(payload)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let audit = try response.content.decode(OwnershipAssignmentDTOV1.self)
                    #expect(audit.ownerID == ownerID)
                    #expect(audit.actorID == admin.id)
                    #expect(audit.reason == "Verified import mapping")
                })
                let assigned = try #require(try await WallpaperCollection.find(collectionID, on: app.db))
                #expect(assigned.ownerID == ownerID)
                #expect(assigned.isApproved)
                #expect(try #require(assigned.lastUpdateDate) > #require(originalDate))
                #expect(try await User.find(ownerID, on: app.db)?.clerkID == clerkID)
                try await app.testing().test(.POST, path, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: adminKey)
                    try $0.content.encode(OwnershipRecoveryRequestDTOV1(ownerID: try admin.requireID(), reason: "Takeover"))
                }, afterResponse: { response in #expect(response.status == .conflict) })
            }
            #expect(try await OwnershipAssignment.query(on: app.db).count() == 2)
        }
    }
}

extension V1IdentityIntegrationTests {
    @Test("Profile edits preserve omitted social links and clear only explicitly empty links")
    func partialSocialUpdates() async throws {
        try await withBackendApp { app in
            let (member, key) = try await user(app, name: "Artist")
            member.socials.github = "original"
            member.socials.website = "https://example.com"
            try await member.save(on: app.db)
            for (query, github, website) in [
                ("name=Updated", "original", "https://example.com" as String?),
                ("github=https://github.com/changed", "https://github.com/changed", "https://example.com" as String?),
                ("website=", "https://github.com/changed", nil as String?)
            ] {
                try await app.testing().test(.PUT, "v1/me?" + query, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: key)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let dto = try response.content.decode(UserDTOV1.self)
                    #expect(dto.name == "Updated")
                    #expect(dto.socials?.github == github)
                    #expect(dto.socials?.website == website)
                })
                let saved = try #require(try await User.find(member.id, on: app.db))
                #expect(saved.socials.github == github)
                #expect(saved.socials.website == website)
            }
        }
    }

}
