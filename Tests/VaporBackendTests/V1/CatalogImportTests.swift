@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Historical catalog import", .serialized)
struct V1CatalogImportTests {
    private let fixture = ImportedUserFixture()

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let names = ["CATALOG_IMPORT_ENABLED"]
        let previous = names.map { ($0, Environment.get($0)) }
        setenv("CATALOG_IMPORT_ENABLED", "true", 1)
        defer {
            for (name, value) in previous {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        }
        try await fixture.withApp { app in
            setenv("FIREBASE_REPLICATION_ENABLED", "false", 1)
            try await test(app)
        }
    }

    private func post(_ app: Application, route: String = "collections", body: String,
                      token: String, expected: HTTPStatus = .ok) async throws {
        try await app.testing().test(.POST, "v1/admin/import/\(route)", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            $0.headers.contentType = .json
            $0.body = ByteBuffer(string: body)
        }, afterResponse: { response async throws in
            #expect(response.status == expected)
        })
    }

    private func body(collectionID: UUID, wallpaperID: UUID, artistID: UUID,
                      name: String = "Historical collection", namespace: String = "source-namespace") -> String {
        """
        {"namespace":"\(namespace)","externalID":"archive/collections/original",
         "recoveryNotes":["preview_uses_existing_full_image_link"],
         "collection":{"id":"\(collectionID)","name":"\(name)","lastUpdateDate":1700000000.123456,
                       "isExclusive":true,"isApproved":true,"artists":[],"tags":["iPhone","Liquid Glass","A,B"],"description":"Original text"},
         "wallpapers":[{"externalID":"archive/wallpapers/original","wallpaper":{"id":"\(wallpaperID)",
                       "lastUpdateDate":1700000001.654321,"name":"Historical wallpaper",
                       "imageURL":"https://imagedelivery.net/account/legacy-image/public",
                       "proxyImageURL":"https://imagedelivery.net/account/legacy-image/thumbnail",
                       "tags":["Mixed Case","A,B"],"keywords":["iOS","With,Comma"],
                       "artists":[{"id":"\(artistID)","name":"Credit","isVerifiedArtist":false}]}}]}
        """
    }

    @Test("Admin import preserves dates, publication, image bytes and ownerless credit; replay never duplicates")
    func preserveAndReplay() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let artist = try await fixture.imported(app)
            let collectionID = UUID(), wallpaperID = UUID()
            let payload = try body(collectionID: collectionID, wallpaperID: wallpaperID, artistID: artist.requireID())
            try await post(app, body: payload, token: token)
            try await post(app, body: payload, token: token)
            let collection = try #require(try await WallpaperCollection.find(collectionID, on: app.db))
            let wall = try #require(try await Wallpaper.find(wallpaperID, on: app.db))
            #expect(collection.isApproved && collection.reviewState == .approved)
            #expect(collection.ownerID == nil && wall.ownerID == nil)
            #expect(collection.tags == ["iPhone", "Liquid Glass", "A,B"])
            #expect(wall.tags == ["Mixed Case", "A,B"] && wall.keywords == ["iOS", "With,Comma"])
            #expect(abs((try #require(collection.lastUpdateDate)).timeIntervalSince1970 - 1700000000.123456) < 0.000002)
            #expect(abs((try #require(wall.lastUpdateDate)).timeIntervalSince1970 - 1700000001.654321) < 0.000002)
            #expect(try await collection.$wallpapers.get(on: app.db).count == 1)
            #expect(try await wall.$artists.get(on: app.db).map(\.id) == [artist.id])
            #expect(try await ImportRecord.query(on: app.db).count() == 2)
            #expect(try await ModerationEvent.query(on: app.db).count() == 1)
            #expect(try await ModerationEvent.query(on: app.db).first()?.reason?.contains("preview_uses_existing_full_image_link") == true)
            #expect(try await UploadAsset.query(on: app.db).count() == 0)
            #expect(try await CollaborationGrant.query(on: app.db).count() == 0)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 0)
            let edited = try body(collectionID: collectionID, wallpaperID: wallpaperID,
                                  artistID: artist.requireID(), name: "Changed")
            try await post(app, body: edited, token: token, expected: .conflict)
            #expect(try await WallpaperCollection.find(collectionID, on: app.db)?.name == "Historical collection")

            let sizedID = UUID(), sizedWallpaperID = UUID()
            let sized = try body(collectionID: sizedID, wallpaperID: sizedWallpaperID, artistID: artist.requireID())
                .replacingOccurrences(of: "/original", with: "/sized")
                .replacingOccurrences(of: "\"description\":\"Original text\"",
                                      with: "\"description\":\"Original text\",\"collectionWallpaperSize\":{\"width\":120.5,\"height\":240},\"adventOfWallpaperDetails\":{\"year\":2025,\"day\":25}")
            try await post(app, body: sized, token: token)
            try await post(app, body: sized, token: token)
            #expect(try await WallpaperCollection.find(sizedID, on: app.db)?.collectionWallpaperSize.toDTO()
                    == WallpaperCollectionSizeDTOV1(width: 120.5, height: 240))
            #expect(try await WallpaperCollection.find(sizedID, on: app.db)?.adventOfWallpaperDetails.toDTO()
                    == AdventOfWallpaperDetailsDTOV1(year: 2025, day: 25))
            try await post(app, body: sized.replacingOccurrences(of: "\"year\":2025", with: "\"year\":2026"),
                           token: token, expected: .conflict)
            try await post(app, body: sized.replacingOccurrences(of: "\"width\":120.5", with: "\"width\":100"),
                           token: token, expected: .conflict)
        }
    }

    @Test("Historical imports preserve input order and replay retains later collection ordering")
    func wallpaperOrder() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let artist = try await fixture.imported(app)
            let collectionID = UUID()
            let ids = [3, 1, 2].map { UUID(uuidString: "00000000-0000-0000-0000-00000000000\($0)")! }
            let payload = try body(collectionID: collectionID, wallpaperID: ids[0], artistID: artist.requireID())
            var json = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            let original = try #require((json["wallpapers"] as? [[String: Any]])?.first)
            json["wallpapers"] = try ids.map { id in
                var item = original
                var wallpaper = try #require(item["wallpaper"] as? [String: Any])
                wallpaper["id"] = id.uuidString
                item["wallpaper"] = wallpaper
                item["externalID"] = id.uuidString
                return item
            }
            let orderedPayload = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
            try await post(app, body: orderedPayload, token: token)
            let collection = try #require(try await WallpaperCollection.find(collectionID, on: app.db))
            #expect(try await collection.orderedWallpaperMemberships(on: app.db).map { $0.$wallpaper.id } == ids)
            #expect(try await collection.orderedWallpaperMemberships(on: app.db).map(\.order) == [0, 1, 2])
            try await WallpaperCollectionWallpaperPivot.query(on: app.db)
                .filter(\.$wallpaper.$id == ids[0]).set(\.$order, to: 3).update()
            try await post(app, body: orderedPayload, token: token)
            #expect(try await collection.orderedWallpaperMemberships(on: app.db).map { $0.$wallpaper.id } == [ids[1], ids[2], ids[0]])
        }
    }

    @Test("Imported arrays stay searchable without normalizing metadata or exposing pending wallpapers")
    func searchImportedMetadata() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let artist = try await fixture.imported(app)
            let collectionID = UUID(), wallpaperID = UUID()
            let payload = try body(collectionID: collectionID, wallpaperID: wallpaperID, artistID: artist.requireID())
            try await post(app, body: payload, token: token)
            let pendingPayload = payload
                .replacingOccurrences(of: collectionID.uuidString, with: UUID().uuidString)
                .replacingOccurrences(of: wallpaperID.uuidString, with: UUID().uuidString)
                .replacingOccurrences(of: "/original", with: "/pending")
                .replacingOccurrences(of: "\"isApproved\":true", with: "\"isApproved\":false")
            try await post(app, body: pendingPayload, token: token)

            // Ordinary string-backed metadata and imported arrays must match in the same query.
            let ordinary = Wallpaper(lastUpdateDate: .now, name: "Ordinary wallpaper",
                                     imageURL: URL(string: "https://example.com/image")!,
                                     proxyImageURL: URL(string: "https://example.com/preview")!,
                                     aiUse: "none", tags: ["Mixed Case"], keywords: ["iOS"])
            try await ordinary.create(on: app.db)
            try await ordinary.$artists.attach(artist, on: app.db)
            let collection = try #require(try await WallpaperCollection.find(collectionID, on: app.db))
            try await collection.$wallpapers.attach(ordinary, on: app.db)
            let extraCollection = WallpaperCollection(lastUpdateDate: .now, name: "Other collection", isExclusive: false,
                                                      aiUse: "none", tags: [], isApproved: true)
            try await extraCollection.create(on: app.db)
            try await extraCollection.$wallpapers.attach(ordinary, on: app.db)

            for (query, ids) in [
                ("MiXeD", [wallpaperID, try ordinary.requireID()]),
                ("IOS", [wallpaperID, try ordinary.requireID()]),
                ("mixed%20ios", [wallpaperID, try ordinary.requireID()]),
                ("with%20comma", [wallpaperID]),
                ("mixed%20absent", []),
                ("absent", [])
            ] {
                try await app.testing().test(.GET, "v1/wallpapers/search?q=\(query)") { response in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperDTOV1>.self)
                    #expect(Set(page.items.compactMap(\.id)) == Set(ids))
                    #expect(page.metadata.total == ids.count)
                }
            }
            for (pageNumber, expectedID) in [(1, try ordinary.requireID()), (2, wallpaperID)] {
                try await app.testing().test(.GET, "v1/wallpapers/search?q=mixed&page=\(pageNumber)&per=1") { response in
                    #expect(response.status == .ok)
                    let page = try response.content.decode(Page<WallpaperDTOV1>.self)
                    #expect(page.items.map(\.id) == [expectedID])
                    #expect(page.metadata.total == 2)
                }
            }
            let imported = try #require(try await Wallpaper.find(wallpaperID, on: app.db))
            #expect(imported.tagsString == nil && imported.keywordsString == nil)
            #expect(imported.tags == ["Mixed Case", "A,B"])
            #expect(imported.keywords == ["iOS", "With,Comma"])
        }
    }

    @Test("Invalid dependencies roll back collection, wallpaper and mappings together")
    func atomicRollback() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let collectionID = UUID(), wallpaperID = UUID()
            try await post(app, body: body(collectionID: collectionID, wallpaperID: wallpaperID, artistID: UUID()),
                           token: token, expected: .badRequest)
            #expect(try await WallpaperCollection.find(collectionID, on: app.db) == nil)
            #expect(try await Wallpaper.find(wallpaperID, on: app.db) == nil)
            #expect(try await ImportRecord.query(on: app.db).count() == 0)
        }
    }

    @Test("Import requires enabled gate, verified admin, and valid request namespace")
    func gates() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let member = try await fixture.imported(app, clerkID: "ordinary-member")
            let memberToken = try await fixture.key(for: member, on: app)
            try await app.testing().test(.GET, "v1/admin/import") { response async throws in
                #expect(response.status == .unauthorized)
            }
            let payload = body(collectionID: UUID(), wallpaperID: UUID(), artistID: UUID())
            try await post(app, body: payload, token: memberToken, expected: .forbidden)
            setenv("CATALOG_IMPORT_ENABLED", "false", 1)
            try await post(app, body: payload, token: token, expected: .serviceUnavailable)
            setenv("CATALOG_IMPORT_ENABLED", "true", 1)
            setenv("FIREBASE_REPLICATION_ENABLED", "true", 1)
            #expect(!FirebaseReplication.isEnabled)
            try await post(app, body: payload, token: token, expected: .badRequest)
            setenv("FIREBASE_REPLICATION_ENABLED", "false", 1)
            let wrong = body(collectionID: UUID(), wallpaperID: UUID(), artistID: UUID(), namespace: "invalid namespace")
            try await post(app, body: wrong, token: token, expected: .badRequest)
        }
    }

    @Test("Profile mappings replay safely and never import identity, access or publisher permissions")
    func profileMapping() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let id = UUID()
            let payload = """
            {"namespace":"source-namespace","externalID":"legacy-auth-uid","isVerifiedArtist":true,
             "profile":{"id":"\(id)","name":"Artist","roles":["artist"],"isTeamMember":false,
                        "clerkID":"forbidden-subject","accessRole":"admin","authorizedPublishers":["\(id)"]}}
            """
            try await post(app, route: "users", body: payload, token: token)
            try await post(app, route: "users", body: payload, token: token)
            let user = try #require(try await User.find(id, on: app.db))
            #expect(user.clerkID == nil && user.accessRole == .member && user.authorizedPublishers.isEmpty)
            #expect(user.isVerifiedArtist)
            #expect(try await ImportRecord.query(on: app.db).count() == 1)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 0)
            let changed = payload.replacingOccurrences(of: "legacy-auth-uid", with: "different-uid")
            try await post(app, route: "users", body: changed, token: token, expected: .conflict)
            let otherID = UUID()
            try await post(app, route: "users", body: payload.replacingOccurrences(of: id.uuidString, with: otherID.uuidString),
                           token: token, expected: .conflict)
            #expect(try await User.find(otherID, on: app.db) == nil)
        }
    }

    @Test("Email-resolved imports reuse linked UUIDs, preserve real accounts, and audit new links")
    func resolvedClerkProfiles() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let real = try await fixture.imported(app, clerkID: "user_existing")
            let id = try real.requireID()
            func payload(_ id: UUID, _ subject: String, _ document: String) -> String {
                """
                {"namespace":"source-namespace","externalID":"\(document)",
                 "clerkID":"\(subject)","isVerifiedArtist":true,
                 "profile":{"id":"\(id)","name":"Different legacy name","roles":["artist"],"isTeamMember":false}}
                """
            }
            try await app.testing().test(.GET, "v1/admin/import/identities/user_existing", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(CatalogImportIdentityResponseDTOV1.self).profile?.id == id)
            })
            let reuse = payload(id, "user_existing", "existing-source")
            try await post(app, route: "users", body: reuse, token: token)
            try await post(app, route: "users", body: reuse, token: token)
            let preserved = try #require(try await User.find(id, on: app.db))
            #expect(preserved.name == real.name && preserved.isTeamMember && !preserved.isVerifiedArtist)
            #expect(try await User.query(on: app.db).filter(\.$clerkID == "user_existing").count() == 1)
            try await post(app, route: "users", body: payload(UUID(), "user_existing", "wrong-source"),
                           token: token, expected: .conflict)
            let newID = UUID()
            let create = payload(newID, "user_new", "new-source")
            try await post(app, route: "users", body: create, token: token)
            try await post(app, route: "users", body: create, token: token)
            #expect(try await User.find(newID, on: app.db)?.clerkID == "user_new")
            #expect(try await User.find(newID, on: app.db)?.accessRole == .member)
            #expect(try await UserClerkLink.query(on: app.db).count() == 1)
            #expect(try await ImportRecord.query(on: app.db).count() == 2)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 0)
        }
    }
    @Test("Capabilities expose only contract details and obsolete source-specific routes are absent")
    func privateCapabilities() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            try await app.testing().test(.GET, "v1/admin/import", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
                let json = try JSONSerialization.jsonObject(with: Data(response.body.readableBytesView)) as! [String: Any]
                #expect(Set(json.keys) == ["version"])
                #expect(json["version"] as? Int == 2)
            })
            try await app.testing().test(.GET, "v1/admin/import/firebase", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in
                #expect(response.status == .notFound)
            })
        }
    }

    @Test("A preexisting exact legacy row can acquire general provenance without overwriting or duplicating")
    func adoptLegacyImport() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let id = UUID()
            let user = User(id: id, name: "Artist", imageURL: URL(string: "about:blank")!, color: "primary", roles: [.artist], isTeamMember: false)
            try await user.create(on: app.db)
            try await FirebaseDocumentMapping(kind: .user, entityID: id, documentID: "legacy-id").create(on: app.db)
            let payload = """
            {"namespace":"source-namespace","externalID":"legacy-id","isVerifiedArtist":false,
             "profile":{"id":"\(id)","name":"Artist","roles":["artist"],"isTeamMember":false}}
            """
            try await post(app, route: "users", body: payload, token: token)
            try await post(app, route: "users", body: payload, token: token)
            #expect(try await User.query(on: app.db).filter(\.$id == id).count() == 1)
            #expect(try await ImportRecord.query(on: app.db).count() == 1)
            #expect(try await FirebaseDocumentMapping.query(on: app.db).count() == 1)
        }
    }

    @Test("Request data scopes mappings across datasets without server namespace configuration")
    func requestNamespaces() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            func payload(_ namespace: String, _ id: UUID) -> String {
                """
                {"namespace":"\(namespace)","externalID":"source/artist","isVerifiedArtist":false,
                 "profile":{"id":"\(id)","name":"Artist","roles":["artist"],"isTeamMember":false}}
                """
            }
            for namespace in ["dataset-one", "dataset-two"] {
                let body = payload(namespace, UUID())
                try await post(app, route: "users", body: body, token: token)
                try await post(app, route: "users", body: body, token: token)
            }
            let references = try await ImportRecord.query(on: app.db).all()
            #expect(references.count == 2)
            #expect(Set(references.map(\.namespace)) == ["dataset-one", "dataset-two"])
            #expect(Set(references.map(\.entityID)).count == 2)
            for invalid in ["", "invalid namespace", "source/path", String(repeating: "x", count: 129)] {
                try await post(app, route: "users", body: payload(invalid, UUID()), token: token, expected: .badRequest)
            }
            let missing = payload("dataset-three", UUID()).replacingOccurrences(of: "\"namespace\":\"dataset-three\",", with: "")
            try await post(app, route: "users", body: missing, token: token, expected: .badRequest)
            #expect(try await ImportRecord.query(on: app.db).count() == 2)
        }
    }

    @Test("Replay refuses to restore removed collections, wallpapers or profiles")
    func deletedRecordsStayDeleted() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let artist = try await fixture.imported(app)
            let collectionID = UUID(), wallpaperID = UUID()
            let original = try body(collectionID: collectionID, wallpaperID: wallpaperID, artistID: artist.requireID())
            try await post(app, body: original, token: token)
            let collection = try #require(try await WallpaperCollection.find(collectionID, on: app.db))
            try await collection.$wallpapers.detachAll(on: app.db)
            try await collection.delete(on: app.db)
            try await post(app, body: original, token: token, expected: .conflict)
            #expect(try await WallpaperCollection.find(collectionID, on: app.db) == nil)

            let wallpaper = try #require(try await Wallpaper.find(wallpaperID, on: app.db))
            try await wallpaper.$artists.detachAll(on: app.db)
            try await wallpaper.delete(on: app.db)
            let nextID = UUID()
            let next = try body(collectionID: nextID, wallpaperID: wallpaperID, artistID: artist.requireID())
                .replacingOccurrences(of: "archive/collections/original", with: "archive/collections/next")
            try await post(app, body: next, token: token, expected: .conflict)
            #expect(try await Wallpaper.find(wallpaperID, on: app.db) == nil)
            #expect(try await WallpaperCollection.find(nextID, on: app.db) == nil)
            #expect(try await ImportRecord.query(on: app.db).count() == 2)

            let userID = UUID()
            let profile = """
            {"namespace":"source-namespace","externalID":"removed-artist","isVerifiedArtist":false,
             "clerkID":"user_removed","profile":{"id":"\(userID)","name":"Artist","roles":["artist"]}}
            """
            try await post(app, route: "users", body: profile, token: token)
            let user = try #require(try await User.find(userID, on: app.db))
            try await user.delete(on: app.db)
            try await post(app, route: "users", body: profile, token: token, expected: .conflict)
            #expect(try await User.find(userID, on: app.db) == nil)
            #expect(try await UserClerkLink.query(on: app.db).count() == 1)
        }
    }

    @Test("An owned wallpaper cannot be reused to publish a historical collection")
    func ownedWallpaperConflict() async throws {
        try await withApp { app in
            let (_, token) = try await fixture.admin(app)
            let artist = try await fixture.imported(app)
            let wallpaperID = UUID()
            try await post(app, body: body(collectionID: UUID(), wallpaperID: wallpaperID, artistID: artist.requireID()), token: token)
            let wallpaper = try #require(try await Wallpaper.find(wallpaperID, on: app.db))
            wallpaper.ownerID = try artist.requireID()
            try await wallpaper.save(on: app.db)
            let id = UUID()
            let next = try body(collectionID: id, wallpaperID: wallpaperID, artistID: artist.requireID())
                .replacingOccurrences(of: "archive/collections/original", with: "archive/collections/next")
            try await post(app, body: next, token: token, expected: .conflict)
            #expect(try await WallpaperCollection.find(id, on: app.db) == nil)
            #expect(try await ImportRecord.query(on: app.db).count() == 2)
        }
    }

}
