@testable import VaporBackend
import Fluent
import SQLKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Durable Firebase replication", .serialized)
struct V1ReplicationTests {
    @Test("Model migration registration preserves queued records and existing string kinds")
    func existingReplicationStorage() async throws {
        let id = try await prepareLegacyReplicationStorage()
        try await withApp { app in
            let event = try #require(try await ReplicationOutbox.query(on: app.db).first())
            #expect(event.kind == .collection)
            #expect(event.entityID == id)
            #expect(try await FirebaseReplication.documentID(kind: .collection, id: id, on: app.db) == "legacy-collection")
            let sql = try #require(app.db as? any SQLDatabase)
            let sequence = try #require(try await sql.select()
                .column(SQLFunction("nextval", args: SQLLiteral.string("replication_delivery_sequence")), as: "generation").first())
            #expect(try sequence.decode(column: "generation", as: Int.self) == 2)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
        }
    }

    @Test("Mutation and outbox roll back together without Firebase credentials")
    func transactionRollback() async throws {
        try await withApp { app in
            let id = UUID()
            do {
                try await app.db.transaction { database in
                    try await makeCollection(id: id).create(on: database)
                    try await FirebaseReplication.enqueueCollection(id: id, on: database)
                    throw ProbeFailure.expected
                }
                Issue.record("Expected rollback")
            } catch ProbeFailure.expected { }
            #expect(try await WallpaperCollection.find(id, on: app.db) == nil)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            try await app.db.transaction { database in
                try await makeCollection(id: id).create(on: database)
                try await FirebaseReplication.enqueueCollection(id: id, on: database)
            }
            #expect(try await WallpaperCollection.find(id, on: app.db) != nil)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
        }
    }

    @Test("Outage retains event and restart retries latest state instead of stale snapshots")
    func failureAndRecovery() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            try await FirebaseReplication.enqueueCollection(id: collection.requireID(), on: app.db)
            let transport = RecordingTransport(failures: 1)
            let now = Date().addingTimeInterval(1)
            let worker = FirebaseReplicationWorker(database: app.db, transport: transport)
            #expect(try await worker.runOnce(now: now))
            let event = try #require(try await ReplicationOutbox.query(on: app.db).first())
            #expect(event.attempts == 1)
            #expect(event.nextAttemptAt > now)
            #expect(try await !worker.runOnce(now: now))
            collection.name = "Updated after outage"
            try await collection.update(on: app.db)
            let restarted = FirebaseReplicationWorker(database: app.db, transport: transport)
            #expect(try await restarted.runOnce(now: now.addingTimeInterval(6)))
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            let delivered = await transport.delivered
            #expect(delivered.last?.documents.first?.fields["name"] == .string("Updated after outage"))
        }
    }

    @Test("Delete survives source deletion and older queued events cannot resurrect it")
    func deletionAndDelayedEvents() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let id = try collection.requireID()
            try await FirebaseReplication.enqueueCollection(id: id, on: app.db)
            try await app.db.transaction { database in
                let intents = try await FirebaseReplication.captureDeletion(kind: .collection, id: id, on: database)
                try await collection.delete(on: database)
                try await FirebaseReplication.enqueueDeletion(intents, on: database)
            }
            let transport = RecordingTransport()
            let worker = FirebaseReplicationWorker(database: app.db, transport: transport)
            #expect(try await worker.runOnce())
            #expect(try await worker.runOnce())
            #expect(try await worker.runOnce())
            let delivered = await transport.delivered
            #expect(delivered.count == 2)
            #expect(delivered.allSatisfy { $0.documents.isEmpty })
            #expect(delivered.allSatisfy { $0.deletePaths == [$0.root] })
        }
    }

    @Test("Pending collections stay in the backend and legacy queued events produce no writes")
    func pendingAndMapping() async throws {
        try await withApp { app in
            let collection = makeCollection()
            collection.isApproved = false
            try await collection.create(on: app.db)
            let id = try collection.requireID()
            try await FirebaseDocumentMapping(kind: .collection, entityID: id, documentID: "legacy-collection").create(on: app.db)
            let projection = try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db)
            #expect(projection.root == "Collections/legacy-collection")
            #expect(projection.documents.isEmpty)
            #expect(projection.deletePaths.isEmpty)
            try await FirebaseReplication.enqueueCollection(id: id, on: app.db)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            try await ReplicationOutbox(kind: .collection, entityID: id).create(on: app.db)
            let transport = RecordingTransport()
            #expect(try await FirebaseReplicationWorker(database: app.db, transport: transport).runOnce())
            #expect(await transport.delivered.isEmpty)
        }
    }

    @Test("Deletion captures exact mapped paths and recreation cancels stale intent")
    func explicitDeletionCapture() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let id = try collection.requireID()
            let wallpaper = Wallpaper(lastUpdateDate: .now, name: "Image", imageURL: URL(string: "https://example.com/image")!,
                proxyImageURL: URL(string: "https://example.com/proxy")!, aiUse: "none", tags: [], keywords: [])
            try await wallpaper.create(on: app.db)
            let wallpaperID = try wallpaper.requireID()
            try await collection.$wallpapers.attach(wallpaper, on: app.db)
            try await FirebaseDocumentMapping(kind: .collection, entityID: id, documentID: "legacy-parent").create(on: app.db)
            try await FirebaseDocumentMapping(kind: .wallpaper, entityID: wallpaperID, documentID: "legacy-image").create(on: app.db)
            let intents = try await FirebaseReplication.captureDeletion(kind: .collection, id: id, on: app.db)
            #expect(intents.map(\.paths) == [
                ["Collections/legacy-parent", "Collections/legacy-parent/Wallpapers/legacy-image"],
                ["QueuedCollections/legacy-parent", "QueuedCollections/legacy-parent/Wallpapers/legacy-image"]
            ])
            let wallpaperIntents = try await FirebaseReplication.captureDeletion(kind: .wallpaper, id: wallpaperID, on: app.db)
            #expect(wallpaperIntents.map(\.paths) == [
                ["Collections/legacy-parent/Wallpapers/legacy-image"],
                ["QueuedCollections/legacy-parent/Wallpapers/legacy-image"]
            ])
            try await collection.$wallpapers.detachAll(on: app.db)
            try await collection.delete(on: app.db)
            try await FirebaseReplication.enqueueDeletion(intents, on: app.db)
            let event = try #require(try await ReplicationOutbox.query(on: app.db).filter(\.$remoteRoot == "Collections/legacy-parent").first())
            #expect(try await FirebaseReplication.projection(for: event, on: app.db).deletePaths == intents[0].paths)
            try await makeCollection(id: id).create(on: app.db)
            #expect(try await FirebaseReplication.projection(for: event, on: app.db).deletePaths.isEmpty)
        }
    }

    @Test("Unmapped Team profiles defer updates and have no guessed deletion target")
    func teamRequiresMapping() async throws {
        try await withApp { app in
            let user = User(clerkID: "clerk-not-firebase", name: "Artist", imageURL: URL(string: "https://example.com/avatar")!,
                color: "blue", isTeamMember: false)
            try await user.create(on: app.db)
            let id = try user.requireID()
            await #expect(throws: (any Error).self) { try await FirebaseReplication.projection(kind: .user, id: id, on: app.db) }
            #expect(try await FirebaseReplication.captureDeletion(kind: .user, id: id, on: app.db).isEmpty)
            try await FirebaseDocumentMapping(kind: .user, entityID: id, documentID: "firebase-auth-uid").create(on: app.db)
            let intents = try await FirebaseReplication.captureDeletion(kind: .user, id: id, on: app.db)
            #expect(intents.first?.paths == ["Team/firebase-auth-uid"])
        }
    }

    @Test("Public projection contains nested images and legacy fields")
    func nestedProjection() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let wallpaper = Wallpaper(lastUpdateDate: .now, name: "Image", imageURL: URL(string: "https://example.com/image")!,
                proxyImageURL: URL(string: "https://example.com/proxy")!, aiUse: "none", tags: ["blue"], keywords: ["sky"])
            try await wallpaper.create(on: app.db)
            try await collection.$wallpapers.attach(wallpaper, on: app.db)
            let projection = try await FirebaseReplication.projection(kind: .collection, id: collection.requireID(), on: app.db)
            #expect(projection.documents.count == 2)
            #expect(projection.documents.last?.fields["image_url"] == .string("https://example.com/image"))
            #expect(projection.documents.last?.name.contains("/Wallpapers/") == true)
        }
    }

    @Test("Profile capture refreshes collection attribution only when requested")
    func selectiveAttributionCapture() async throws {
        try await withApp { app in
            let user = User(clerkID: "capture-test", name: "Artist", imageURL: URL(string: "https://example.com/avatar")!,
                color: "blue", isTeamMember: false)
            try await user.create(on: app.db)
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let wallpaper = Wallpaper(lastUpdateDate: .now, name: "Image", imageURL: URL(string: "https://example.com/image")!,
                proxyImageURL: URL(string: "https://example.com/proxy")!, aiUse: "none", tags: [], keywords: [])
            try await wallpaper.create(on: app.db)
            try await collection.$wallpapers.attach(wallpaper, on: app.db)
            try await wallpaper.$artists.attach(user, on: app.db)
            try await FirebaseReplication.enqueueUser(id: user.requireID(), on: app.db)
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .collection).count() == 0)
            try await FirebaseReplication.enqueueUser(id: user.requireID(), refreshCollections: true, on: app.db)
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .collection).count() == 1)
        }
    }

    @Test("Worker lock allows producers to commit before its snapshot is established")
    func workerLockSnapshot() async throws {
        try await withApp { app in
            try await app.db.transaction { workerDB in
                try await DatabaseRows.beginSnapshot(on: workerDB)
                try await DatabaseRows.lockTable(ReplicationOutbox.self, on: workerDB)
                // A separate producer must commit while the worker holds its lock.
                try await app.db.transaction { producerDB in
                    let producerSQL = try #require(producerDB as? any SQLDatabase)
                    try await producerSQL.raw("SET LOCAL lock_timeout = '2s'").run()
                    let collection = makeCollection()
                    try await collection.create(on: producerDB)
                    try await FirebaseReplication.enqueueCollection(id: collection.requireID(), on: producerDB)
                }
                // The lock itself must not freeze an older repeatable-read snapshot.
                #expect(try await ReplicationOutbox.query(on: workerDB).count() == 1)
            }
        }
    }

    @Test("Concurrent workers cannot overtake an in-flight aggregate")
    func concurrentWorkers() async throws {
        try await withApp { app in
            let id = UUID()
            try await makeCollection(id: id).create(on: app.db)
            try await FirebaseReplication.enqueueCollection(id: id, on: app.db)
            let transport = PausedTransport()
            let first = FirebaseReplicationWorker(database: app.db, transport: transport)
            let second = FirebaseReplicationWorker(database: app.db, transport: RecordingTransport())
            async let running = first.runOnce()
            await transport.waitForEntry()
            let acquired = try await second.runOnce()
            await transport.resume()
            #expect(!acquired)
            let completed = try await running
            #expect(completed)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }

    @Test("Team mapping preserves public artists without exposing private data")
    func publicTeamProjection() async throws {
        try await withApp { app in
            let user = User(clerkID: "private-subject", name: "Artist", imageURL: URL(string: "https://example.com/avatar")!,
                color: "blue", roles: [.developer], isTeamMember: true, authorizedPublishers: [UUID()])
            try await user.create(on: app.db)
            let id = try user.requireID()
            try await FirebaseDocumentMapping(kind: .user, entityID: id, documentID: "legacy-user").create(on: app.db)
            let projection = try await FirebaseReplication.projection(kind: .user, id: id, on: app.db)
            #expect(projection.root == "Team/legacy-user")
            let fields = try #require(projection.documents.first?.fields)
            #expect(fields["roles"] == .strings(["developer"]))
            #expect(fields["primary_role"] == .string("developer"))
            #expect(fields["is_verified_artist"] == .boolean(false))
            #expect(fields["access_role"] == nil)
            // These required fields match the legacy iOS TeamMember decoder's shape.
            let legacy = ["name": user.name, "primary_role": fields["primary_role"]!.stringValue!,
                "roles": fields["roles"]!.arrayValue!.values.compactMap(\.stringValue)] as [String: Any]
            let decoded = try JSONDecoder().decode(LegacyTeamShape.self, from: JSONSerialization.data(withJSONObject: legacy))
            #expect(decoded.primaryRole == .developer)
            #expect(decoded.roles == [.developer])
            #expect(fields["clerk_id"] == nil)
            #expect(fields["authorized_publishers"] == nil)
            #expect(fields["cf_profile_image_url"] == .string("https://example.com/avatar"))
            user.isTeamMember = false
            user.isVerifiedArtist = true
            try await user.update(on: app.db)
            let artist = try await FirebaseReplication.projection(kind: .user, id: id, on: app.db)
            #expect(artist.documents.first?.fields["order"] == .integer(-1))
            #expect(artist.documents.first?.fields["is_team_member"] == .boolean(false))
            #expect(artist.documents.first?.fields["is_verified_artist"] == .boolean(true))
            user.roles = []
            user.primaryRole = nil
            try await user.update(on: app.db)
            let fallback = try await FirebaseReplication.projection(kind: .user, id: id, on: app.db)
            #expect(fallback.documents.first?.fields["primary_role"] == .string("artist"))
            try await user.delete(on: app.db)
            let removed = try await FirebaseReplication.projection(kind: .user, id: id, on: app.db)
            #expect(removed.documents.isEmpty)
        }
    }

    @Test("Only explicit paths delete; updates retain legacy fields and nested socials")
    func commitPlanning() throws {
        let prefix = "projects/test/databases/(default)/documents"
        let root = "Collections/collection"
        let projection = FirebaseProjection(root: root, documents: [.init(name: root, fields: [
            "name": .string("Collection"), "socials": .init(mapValue: .init(fields: ["instagram": .string("new")]))
        ])], childCollection: "Wallpapers")
        let writes = try FirestoreReplicationTransport.writes(for: projection, prefix: prefix)
        #expect(writes.count == 1)
        #expect(writes.allSatisfy { $0.delete == nil })
        #expect(writes.first?.updateMask?.fieldPaths == ["name", "socials.instagram"])
        let missing = FirebaseProjection(root: root, documents: [], childCollection: "Wallpapers")
        #expect(try FirestoreReplicationTransport.writes(for: missing, prefix: prefix).isEmpty)
        let deletion = FirebaseProjection(root: root, documents: [], childCollection: nil,
            deletePaths: [root, "\(root)/Wallpapers/known"])
        let deletes = try FirestoreReplicationTransport.writes(for: deletion, prefix: prefix)
        #expect(deletes.map(\.delete) == ["\(prefix)/\(root)", "\(prefix)/\(root)/Wallpapers/known"])
        let invalid = FirebaseProjection(root: root, documents: [], childCollection: nil, deletePaths: ["Team/unrelated"])
        #expect(throws: (any Error).self) { try FirestoreReplicationTransport.writes(for: invalid, prefix: prefix) }
        let queued = FirebaseProjection(root: "QueuedCollections/retired", documents: [
            .init(name: "QueuedCollections/retired", fields: ["name": .string("Retired queue")])
        ], childCollection: nil)
        #expect(throws: (any Error).self) { try FirestoreReplicationTransport.writes(for: queued, prefix: prefix) }
        #expect(FirebaseReplicationWorker<RecordingTransport>.retryDelay(attempt: 30) == 3_600)
    }

    @Test("HTTP adapter fences delayed publication after deletion and retries compare-and-set conflicts")
    func remoteFencing() async throws {
        let app = try await makeTestApplication()
        do {
            let server = FakeFirestoreServer()
            let client = TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { try await server.respond($0) }
            let transport = FirestoreReplicationTransport(client: client,
                configuration: .init(projectID: "test", databaseID: "(default)", clientEmail: "unused", privateKey: "unused"),
                tokenProvider: { "offline-test-token" })
            let root = "Team/artist"
            var published = FirebaseProjection(root: root, documents: [.init(name: root, fields: ["name": .string("Artist")])],
                childCollection: nil, generation: 2)
            try await transport.reconcile(published)
            let tombstone = FirebaseProjection(root: root, documents: [], childCollection: nil, generation: 3, deletePaths: [root])
            try await transport.reconcile(tombstone)
            try await transport.reconcile(published)
            #expect(await server.generation == 3)
            #expect(await server.publicDocument == nil)
            #expect(await server.commitCount == 2)
            await server.conflictOnNextCommit()
            published.generation = 4
            await #expect(throws: (any Error).self) { try await transport.reconcile(published) }
            #expect(await server.publicDocument == nil)
            try await transport.reconcile(published)
            #expect(await server.publicDocument != nil)
            #expect(await server.generation == 4)
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Large tombstones resume after partial delivery and fence delayed cleanup")
    func largeTombstones() async throws {
        let app = try await makeTestApplication()
        do {
            let server = FakeFirestoreServer()
            let transport = FirestoreReplicationTransport(
                client: TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { try await server.respond($0) },
                configuration: .init(projectID: "test", databaseID: "(default)", clientEmail: "unused", privateKey: "unused"),
                tokenProvider: { "offline-test-token" })
            let root = "Collections/large"
            let childPrefix = "projects/test/databases/(default)/documents/\(root)/Wallpapers/"
            await server.seedChildren(prefix: childPrefix, count: 951)
            await server.failCommit(number: 3)
            let tombstone = FirebaseProjection(root: root, documents: [], childCollection: "Wallpapers", generation: 2,
                deletePaths: [root] + (0..<950).map { "\(root)/Wallpapers/\($0)" })
            await #expect(throws: (any Error).self) { try await transport.reconcile(tombstone) }
            #expect(await server.publicDocument == nil)
            #expect(await server.children.count == 52)
            #expect(await server.incomplete)
            // Retry the exact generation, including after a lost acknowledgement.
            try await transport.reconcile(tombstone)
            #expect(await server.children == Set([childPrefix + "950"]))
            #expect(await server.listingCount == 0)
            #expect(await server.incomplete == false)
            let delivered = await server.commitCount
            try await transport.reconcile(tombstone)
            #expect(await server.commitCount == delivered)

            await server.seedChildren(prefix: childPrefix, count: 450)
            await server.pauseNextChildCommit()
            let cleanup = Task { try await transport.reconcile(FirebaseProjection(
                root: root, documents: [], childCollection: "Wallpapers", generation: 3,
                deletePaths: [root] + (0..<450).map { "\(root)/Wallpapers/\($0)" })) }
            await server.waitForPausedCommit()
            let newer = FirebaseProjection(root: root, documents: [
                .init(name: root, fields: ["name": .string("New")]),
                .init(name: "\(root)/Wallpapers/0", fields: ["name": .string("Kept")])
            ], childCollection: "Wallpapers", generation: 4)
            try await transport.reconcile(newer)
            await server.resumeCommit()
            await #expect(throws: (any Error).self) { try await cleanup.value }
            #expect(await server.publicDocument != nil)
            #expect(await server.children.contains(childPrefix + "0"))
            #expect(await server.generation == 4)
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Profile endpoint commits its outbox event with Firebase disabled")
    func profileEndpointCapture() async throws {
        try await withApp { app in
            let user = User(
                clerkID: "user_replication_profile_test",
                name: "Before",
                imageURL: URL(string: "https://example.com/avatar")!,
                color: "blue",
                isTeamMember: true
            )
            try await user.create(on: app.db)
            let rawKey = "sk_replication_profile_test"
            let key = try User.AccessKey(name: "test", key: rawKey)
            key.$user.id = try user.requireID()
            try await key.create(on: app.db)
            try await app.testing().test(.PUT, "v1/me?name=After", beforeRequest: { request in
                request.headers.bearerAuthorization = .init(token: rawKey)
            }, afterResponse: { response async throws in
                #expect(response.status == .ok)
            })
            let updated = try #require(try await User.find(user.id, on: app.db))
            #expect(updated.name == "After")
            let event = try #require(try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .user).first())
            #expect(event.entityID == user.id)
            #expect(event.attempts == 0)
        }
    }

    private func makeCollection(id: UUID = UUID()) -> WallpaperCollection {
        .init(id: id, lastUpdateDate: .now, name: "Collection", isExclusive: false, aiUse: "none", tags: [], isApproved: true)
    }
}

private enum ProbeFailure: Error {
    case expected
}
private actor RecordingTransport: FirebaseReplicationTransport {
    var failures: Int
    var delivered: [FirebaseProjection] = []
    init(failures: Int = 0) { self.failures = failures }
    func reconcile(_ projection: FirebaseProjection) async throws {
        if failures > 0 { failures -= 1; throw ProbeFailure.expected }
        delivered.append(projection)
    }
}

private actor PausedTransport: FirebaseReplicationTransport {
    var entered = false
    var entryWaiter: CheckedContinuation<Void, Never>?
    var release: CheckedContinuation<Void, Never>?
    func waitForEntry() async {
        if entered { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }
    func reconcile(_ projection: FirebaseProjection) async throws {
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { release = $0 }
    }
    func resume() { release?.resume(); release = nil }
}

private actor FakeFirestoreServer {
    var generation: Int?
    var publicDocument: String?
    var commitCount = 0
    var listingCount = 0
    var version = 0
    var conflict = false
    var incomplete = false
    var managedPaths: [String] = []
    var fingerprints: [String: Any] = [:]
    var changedPaths: [String] = []
    var children = Set<String>()
    var failedCommit: Int?
    var pauseChild = false
    var paused = false
    var release: CheckedContinuation<Void, Never>?
    var entry: CheckedContinuation<Void, Never>?
    func seedChildren(prefix: String, count: Int) {
        children = Set((0..<count).map { prefix + String($0) })
        publicDocument = "legacy"
    }
    func failCommit(number: Int) { failedCommit = number }
    func pauseNextChildCommit() { pauseChild = true }
    func waitForPausedCommit() async {
        if !paused { await withCheckedContinuation { entry = $0 } }
    }
    func resumeCommit() { release?.resume(); release = nil }
    func conflictOnNextCommit() { conflict = true }
    func respond(_ request: ClientRequest) async throws -> ClientResponse {
        if request.method == .GET {
            if request.url.string.contains("/Wallpapers") {
                listingCount += 1
                let names = children.sorted().prefix(300)
                return try json(["documents": names.map { ["name": $0] }])
            }
            guard let generation else { return .init(status: .notFound) }
            return try json(["fields": ["generation": ["integerValue": String(generation)], "incomplete": ["booleanValue": incomplete],
                "managed_paths": ["arrayValue": managedPaths.isEmpty ? [:] : ["values": managedPaths.map { ["stringValue": $0] }]],
                "fingerprints": ["mapValue": fingerprints.isEmpty ? [:] : ["fields": fingerprints]]], "updateTime": "v\(version)"])
        }
        guard let body = request.body,
              let object = try JSONSerialization.jsonObject(with: Data(buffer: body)) as? [String: Any],
              let writes = object["writes"] as? [[String: Any]],
              let marker = writes.last,
              let condition = marker["currentDocument"] as? [String: Any] else { throw ProbeFailure.expected }
        if pauseChild, writes.contains(where: { ($0["delete"] as? String)?.contains("/Wallpapers/") == true }) {
            pauseChild = false
            paused = true
            entry?.resume(); entry = nil
            await withCheckedContinuation { release = $0 }
        }
        if failedCommit == commitCount + 1 { failedCommit = nil; return .init(status: .serviceUnavailable) }
        if conflict { conflict = false; version += 1; return .init(status: .conflict) }
        let matches = generation == nil ? condition["exists"] as? Bool == false : condition["updateTime"] as? String == "v\(version)"
        guard matches else { return .init(status: .conflict) }
        guard let update = marker["update"] as? [String: Any],
              let fields = update["fields"] as? [String: Any],
              let value = fields["generation"] as? [String: String],
              let integer = value["integerValue"], let incoming = Int(integer) else { throw ProbeFailure.expected }
        generation = incoming
        incomplete = (fields["incomplete"] as? [String: Bool])?["booleanValue"] == true
        let pathsField = fields["managed_paths"] as? [String: Any]
        let pathArray = pathsField?["arrayValue"] as? [String: Any]
        managedPaths = (pathArray?["values"] as? [[String: String]])?.compactMap { $0["stringValue"] } ?? []
        fingerprints = ((fields["fingerprints"] as? [String: Any])?["mapValue"] as? [String: Any])?["fields"] as? [String: Any] ?? [:]
        version += 1
        commitCount += 1
        for write in writes.dropLast() {
            if let path = write["delete"] as? String {
                if path.contains("/Wallpapers/") { children.remove(path) } else { publicDocument = nil }
            }
            if let update = write["update"] as? [String: Any], let path = update["name"] as? String {
                changedPaths.append(path)
                if path.contains("/Wallpapers/") { children.insert(path) } else { publicDocument = "published" }
            }
        }
        return try json([:])
    }
    private func json(_ object: [String: Any]) throws -> ClientResponse {
        var headers = HTTPHeaders()
        headers.contentType = .json
        return .init(headers: headers, body: ByteBuffer(bytes: try JSONSerialization.data(withJSONObject: object)))
    }
}

private struct LegacyTeamShape: Decodable {
    let name: String
    let primaryRole: Role
    let roles: [Role]
    enum CodingKeys: String, CodingKey {
        case name
        case roles
        case primaryRole = "primary_role"
    }
}

extension V1ReplicationTests {
    @Test("Collection edits withdraw the published copy once and later approval cancels stale withdrawal")
    func unpublicationLifecycle() async throws {
        try await withApp { app in
            let user = User(clerkID: "unpublication-owner", name: "Artist", imageURL: URL(string: "https://example.com/avatar")!,
                            color: "blue", roles: [.artist], isTeamMember: true)
            try await user.create(on: app.db)
            let key = try User.AccessKey(name: "test", key: "sk_unpublication_test")
            key.$user.id = try user.requireID()
            try await key.create(on: app.db)
            let collection = makeCollection()
            collection.ownerID = try user.requireID()
            try await collection.create(on: app.db)
            let id = try collection.requireID()
            let wall = Wallpaper(name: "Image", imageURL: URL(string: "https://example.com/image")!,
                                 proxyImageURL: URL(string: "https://example.com/proxy")!, aiUse: "none", tags: [], keywords: [])
            wall.ownerID = try user.requireID()
            try await wall.create(on: app.db)
            try await wall.$artists.attach(user, on: app.db)
            try await collection.$wallpapers.attach(wall, on: app.db)
            try await FirebaseDocumentMapping(kind: .collection, entityID: id, documentID: "legacy-publication").create(on: app.db)

            // Metadata edits retain membership and enqueue just one publication withdrawal.
            try await app.testing().test(.PUT, "v1/wallpapers/url/\(wall.requireID())", beforeRequest: { request in
                request.headers.bearerAuthorization = .init(token: "sk_unpublication_test")
                try request.content.encode(WallpaperUpdateWithURLDTOV1(name: "Edited"))
            }, afterResponse: { response in #expect(response.status == .ok) })
            let events = try await ReplicationOutbox.query(on: app.db).all()
            try #require(events.count == 1)
            #expect(events[0].operation == .unpublish)
            #expect(events[0].remoteRoot == "Collections/legacy-publication")
            #expect(Set(events[0].deletePaths) == ["Collections/legacy-publication",
                "Collections/legacy-publication/Wallpapers/\(wall.id!.uuidString)"])
            #expect(try await Wallpaper.find(wall.id, on: app.db) != nil)
            let withdrawal = try await FirebaseReplication.projection(for: events[0], on: app.db)
            #expect(withdrawal.documents.isEmpty)
            #expect(withdrawal.deletePaths == events[0].deletePaths)

            let current = try #require(try await WallpaperCollection.find(id, on: app.db))
            current.isApproved = true
            try await current.save(on: app.db)
            #expect(try await FirebaseReplication.projection(for: events[0], on: app.db).deletePaths.isEmpty)
            try await FirebaseReplication.enqueueCollection(id: id, on: app.db)
            let transport = RecordingTransport()
            let worker = FirebaseReplicationWorker(database: app.db, transport: transport)
            #expect(try await worker.runOnce())
            #expect(await transport.delivered.isEmpty)
            #expect(try await worker.runOnce())
            let delivered = await transport.delivered
            #expect(delivered.count == 1)
            #expect(delivered[0].root == "Collections/legacy-publication")
            #expect(delivered[0].deletePaths.isEmpty)

            // Unlinking must capture the old published child before detachment,
            // including legacy publications that do not yet have marker path history.
            let replacement = Wallpaper(name: "Replacement", imageURL: URL(string: "https://example.com/replacement")!,
                                        proxyImageURL: URL(string: "https://example.com/thumbnail")!, aiUse: "none", tags: [], keywords: [])
            replacement.ownerID = try user.requireID()
            try await replacement.create(on: app.db)
            try await replacement.$artists.attach(user, on: app.db)
            try await app.testing().test(.DELETE, "v1/collections/\(id)/wallpapers/\(wall.requireID())", beforeRequest: { request in
                request.headers.bearerAuthorization = .init(token: "sk_unpublication_test")
            }, afterResponse: { response in #expect(response.status == .noContent) })
            try await app.testing().test(.PUT, "v1/collections/\(id)/wallpapers/\(replacement.requireID())", beforeRequest: { request in
                request.headers.bearerAuthorization = .init(token: "sk_unpublication_test")
            }, afterResponse: { response in #expect(response.status == .noContent) })
            let replacementEvents = try await ReplicationOutbox.query(on: app.db).all()
            try #require(replacementEvents.count == 1)
            #expect(replacementEvents[0].operation == .unpublish)
            #expect(replacementEvents[0].deletePaths.contains("Collections/legacy-publication/Wallpapers/\(wall.id!.uuidString)"))
            #expect(!replacementEvents[0].deletePaths.contains("Collections/legacy-publication/Wallpapers/\(replacement.id!.uuidString)"))
            let replaced = try #require(try await WallpaperCollection.find(id, on: app.db))
            #expect(try await replaced.$wallpapers.get(on: app.db).map(\.id) == [replacement.id])
        }
    }

    @Test("Unpublication rollback preserves approval and discards withdrawal intent")
    func unpublicationRollback() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            do {
                try await app.db.transaction { db in
                    let current = try #require(try await WallpaperCollection.find(collection.id, on: db))
                    try await CatalogAccess.invalidate(current, on: db)
                    throw ProbeFailure.expected
                }
            } catch ProbeFailure.expected { }
            #expect(try await WallpaperCollection.find(collection.id, on: app.db)?.isApproved == true)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }

    @Test("Root withdrawal removes recorded detached wallpapers in resumable batches and preserves unknown children")
    func recordedPublicationWithdrawal() async throws {
        let app = try await makeTestApplication()
        do {
            let server = FakeFirestoreServer()
            let transport = FirestoreReplicationTransport(
                client: TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { try await server.respond($0) },
                configuration: .init(projectID: "test", databaseID: "(default)", clientEmail: "unused", privateKey: "unused"),
                tokenProvider: { "offline-test-token" })
            let root = "Collections/withdrawal"
            let prefix = "projects/test/databases/(default)/documents/\(root)/Wallpapers/"
            await server.seedChildren(prefix: prefix, count: 451)
            let original = [MirrorDocument(name: root, fields: ["name": .string("Original")])] + (0..<449).map {
                MirrorDocument(name: "\(root)/Wallpapers/\($0)", fields: ["name": .string("Image")])
            }
            try await transport.reconcile(.init(root: root, documents: original, childCollection: "Wallpapers", generation: 1))
            try await transport.reconcile(.init(root: root, documents: [
                .init(name: root, fields: ["name": .string("Changed")]),
                .init(name: "\(root)/Wallpapers/449", fields: ["name": .string("New image")])
            ], childCollection: "Wallpapers", generation: 2))
            await server.failCommit(number: 4)
            let withdrawal = FirebaseProjection(root: root, documents: [], childCollection: nil, generation: 3,
                deletePaths: [root, "\(root)/Wallpapers/449"])
            await #expect(throws: (any Error).self) { try await transport.reconcile(withdrawal) }
            #expect(await server.incomplete)
            try await transport.reconcile(withdrawal)
            #expect(await server.publicDocument == nil)
            #expect(await server.children == [prefix + "450"])
            #expect(await server.managedPaths.isEmpty)
            #expect(await server.listingCount == 0)
            #expect(await server.incomplete == false)
            // A timed-out older publication cannot restore the withdrawn root.
            try await transport.reconcile(.init(root: root, documents: original, childCollection: "Wallpapers", generation: 2))
            #expect(await server.publicDocument == nil)
            // A newer approval restores the root and unchanged wallpapers after withdrawal.
            try await transport.reconcile(.init(root: root, documents: original, childCollection: "Wallpapers", generation: 4))
            #expect(await server.publicDocument != nil)
            #expect(await server.children == Set((0..<449).map { prefix + String($0) }).union([prefix + "450"]))
            #expect(await server.generation == 4)
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private func withApp(replicationEnabled: Bool = true, _ test: (Application) async throws -> Void) async throws {
        let previous = Environment.get("FIREBASE_REPLICATION_ENABLED")
        setenv("FIREBASE_REPLICATION_ENABLED", replicationEnabled ? "true" : "false", 1)
        defer {
            if let previous {
                setenv("FIREBASE_REPLICATION_ENABLED", previous, 1)
            } else {
                unsetenv("FIREBASE_REPLICATION_ENABLED")
            }
        }
        try await withBackendApp { app in
            try await test(app)
        }
    }

    @Test("Disabled replication neither captures nor queues work")
    func disabledReplication() async throws {
        try await withApp(replicationEnabled: false) { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let id = try collection.requireID()

            try await FirebaseReplication.enqueueCollection(id: id, on: app.db)
            let deletions = try await FirebaseReplication.captureDeletion(
                kind: .collection, id: id, on: app.db)
            try await FirebaseReplication.enqueueDeletion([
                .init(kind: .collection, entityID: id, root: "Collections/ignored", paths: ["Collections/ignored"])
            ], on: app.db)

            #expect(deletions.isEmpty)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }

    @Test("Import mode overrides replication capture and pauses queued delivery")
    func importOverridesReplication() async throws {
        try await withApp { app in
            let previous = Environment.get("CATALOG_IMPORT_ENABLED")
            defer {
                if let previous { setenv("CATALOG_IMPORT_ENABLED", previous, 1) }
                else { unsetenv("CATALOG_IMPORT_ENABLED") }
            }
            setenv("CATALOG_IMPORT_ENABLED", "false", 1)
            let collection = makeCollection()
            try await collection.create(on: app.db)
            try await FirebaseReplication.enqueueCollection(id: collection.requireID(), on: app.db)
            let transport = RecordingTransport()
            let worker = FirebaseReplicationWorker(database: app.db, transport: transport)

            setenv("CATALOG_IMPORT_ENABLED", "true", 1)
            #expect(!FirebaseReplication.isEnabled)
            try await FirebaseReplication.enqueueCollection(id: collection.requireID(), on: app.db)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
            #expect(try await !worker.runOnce())
            #expect(await transport.delivered.isEmpty)

            setenv("CATALOG_IMPORT_ENABLED", "false", 1)
            #expect(FirebaseReplication.isEnabled)
            #expect(try await worker.runOnce())
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            #expect(await transport.delivered.count == 1)
        }
    }

    @Test("A delivery rolled back locally never reuses its remote generation")
    func generationSurvivesRollback() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            try await FirebaseReplication.enqueueCollection(id: collection.requireID(), on: app.db)
            let transport = RecordingTransport()
            app.databases.middleware.use(FailReplicationAcknowledgement())
            let worker = FirebaseReplicationWorker(database: app.db, transport: transport)
            await #expect(throws: (any Error).self) { try await worker.runOnce() }
            app.databases.middleware.clear()
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
            let retryWorker = FirebaseReplicationWorker(database: app.db, transport: transport)
            #expect(try await retryWorker.runOnce())
            let deliveries = await transport.delivered
            try #require(deliveries.count == 2)
            #expect(deliveries[1].generation > deliveries[0].generation)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }
}

/// Forces rollback after transport succeeds, including failure to persist retry state.
private struct FailReplicationAcknowledgement: AsyncModelMiddleware {
    typealias Model = ReplicationOutbox

    func delete(model: Model, force: Bool, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        throw ProbeFailure.expected
    }

    func update(model: Model, on db: any Database, next: any AnyAsyncModelResponder) async throws {
        throw ProbeFailure.expected
    }
}


extension V1ReplicationTests {
    @Test("Cleared social links remain masked without touching unknown siblings")
    func clearedSocialLinks() async throws {
        try await withApp { app in
            let user = User(clerkID: "social-fixture", name: "Artist", imageURL: URL(string: "https://example.com/avatar")!,
                color: "blue", isTeamMember: false)
            user.socials.instagram = "old"
            user.socials.website = "https://example.com"
            try await user.create(on: app.db)
            let id = try user.requireID()
            try await FirebaseDocumentMapping(kind: .user, entityID: id, documentID: "social-artist").create(on: app.db)
            user.socials.instagram = nil
            try await user.update(on: app.db)
            let projection = try await FirebaseReplication.projection(kind: .user, id: id, on: app.db)
            let write = try #require(try FirestoreReplicationTransport.writes(for: projection, prefix: "documents").first)
            let mask = try #require(write.updateMask?.fieldPaths)
            #expect(mask.contains("socials.instagram"))
            #expect(!mask.contains("socials"))
            #expect(!mask.contains("socials.unknown"))
            let fields = try #require(write.update?.fields["socials"]?.mapValue?.fields)
            #expect(fields["instagram"] == .null)
            #expect(fields["website"] == .string("https://example.com"))
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(write)) as? [String: Any]
            let update = encoded?["update"] as? [String: Any]
            let jsonFields = update?["fields"] as? [String: Any]
            let socials = jsonFields?["socials"] as? [String: Any]
            let map = socials?["mapValue"] as? [String: Any]
            let leaves = map?["fields"] as? [String: Any]
            #expect((leaves?["instagram"] as? [String: String]) == ["nullValue": "NULL_VALUE"])
        }
    }
}


extension V1ReplicationTests {
    @Test("Batched projection retains mapped paths, fallback IDs, and distinct artist credits")
    func batchedProjection() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let artist = User(clerkID: "batch-artist", name: "Artist", imageURL: URL(string: "https://example.com/avatar")!,
                color: "blue", isTeamMember: false)
            try await artist.create(on: app.db)
            var ids: [UUID] = []
            for index in 0..<3 {
                let wallpaper = Wallpaper(lastUpdateDate: .now, name: "Image \(index)", imageURL: URL(string: "https://example.com/image")!,
                    proxyImageURL: URL(string: "https://example.com/proxy")!, aiUse: "none", tags: [], keywords: [])
                try await wallpaper.create(on: app.db)
                try await collection.$wallpapers.attach(wallpaper, on: app.db)
                try await wallpaper.$artists.attach(artist, on: app.db)
                ids.append(try wallpaper.requireID())
            }
            let mapping = FirebaseDocumentMapping(kind: .wallpaper, entityID: ids[0], documentID: "legacy-image")
            try await mapping.create(on: app.db)
            let projection = try await FirebaseReplication.projection(kind: .collection, id: collection.requireID(), on: app.db)
            #expect(Set(projection.documents.map(\.name)) == Set([
                projection.root, "\(projection.root)/Wallpapers/legacy-image",
                "\(projection.root)/Wallpapers/\(ids[1])", "\(projection.root)/Wallpapers/\(ids[2])"
            ]))
            #expect(projection.documents.allSatisfy { $0.fields["artist"] == .strings(["Artist"]) })
            mapping.documentID = "invalid/path"
            try await mapping.update(on: app.db)
            await #expect(throws: (any Error).self) {
                try await FirebaseReplication.projection(kind: .collection, id: collection.requireID(), on: app.db)
            }
        }
    }
}


extension V1ReplicationTests {
    @Test("Duplicate visible invalidations deliver one current snapshot")
    func duplicateInvalidations() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let id = try collection.requireID()
            try await FirebaseReplication.enqueueCollection(id: id, on: app.db)
            try await FirebaseReplication.enqueueCollection(id: id, on: app.db)
            let transport = RecordingTransport()
            let worker = FirebaseReplicationWorker(database: app.db, transport: transport)
            #expect(try await worker.runOnce())
            #expect(try await !worker.runOnce())
            #expect(await transport.delivered.count == 1)
        }
    }
}


extension V1ReplicationTests {
    @Test("Reattaching the same artist set leaves every projected document unchanged")
    func stableArtists() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let wall = Wallpaper(name: "Image", imageURL: URL(string: "https://example.com/image")!,
                proxyImageURL: URL(string: "https://example.com/proxy")!, aiUse: "none", tags: [], keywords: [])
            try await wall.create(on: app.db)
            try await collection.$wallpapers.attach(wall, on: app.db)
            let first = User(name: "First", imageURL: URL(string: "https://example.com/avatar")!, color: "blue", isTeamMember: false)
            let second = User(name: "Second", imageURL: URL(string: "https://example.com/avatar")!, color: "blue", isTeamMember: false)
            try await first.create(on: app.db)
            try await second.create(on: app.db)
            try await wall.$artists.attach(first, on: app.db)
            try await wall.$artists.attach(second, on: app.db)
            let before = try await FirebaseReplication.projection(kind: .collection, id: collection.requireID(), on: app.db)
            try await wall.$artists.detachAll(on: app.db)
            try await wall.$artists.attach(second, on: app.db)
            try await wall.$artists.attach(first, on: app.db)
            let after = try await FirebaseReplication.projection(kind: .collection, id: collection.requireID(), on: app.db)
            #expect(before.documents == after.documents)
        }
    }
}


extension V1ReplicationTests {
    @Test("Identical retries and unrelated children avoid public writes while advancing the fence")
    func contentAwareDelivery() async throws {
        let app = try await makeTestApplication()
        do {
            let server = FakeFirestoreServer()
            let transport = FirestoreReplicationTransport(client: TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { try await server.respond($0) },
                configuration: .init(projectID: "test", databaseID: "(default)", clientEmail: "unused", privateKey: "unused"),
                tokenProvider: { "offline-test-token" })
            let root = "Collections/content"
            func snapshot(_ name: String, generation: Int) -> FirebaseProjection {
                .init(root: root, documents: [
                    .init(name: root, fields: ["artist": .strings([name])]),
                    .init(name: root + "/Wallpapers/affected", fields: ["artist": .strings([name])]),
                    .init(name: root + "/Wallpapers/unrelated", fields: ["artist": .strings(["Other"])])
                ], childCollection: "Wallpapers", generation: generation)
            }
            try await transport.reconcile(snapshot("Artist", generation: 1))
            try await transport.reconcile(snapshot("Artist", generation: 2))
            #expect(await server.changedPaths.count == 3)
            #expect(await server.generation == 2)
            try await transport.reconcile(snapshot("Renamed", generation: 3))
            #expect(await server.changedPaths.count == 5)
            #expect(await server.changedPaths.filter { $0.hasSuffix("/unrelated") }.count == 1)
            try await transport.reconcile(snapshot("Artist", generation: 1))
            #expect(await server.changedPaths.count == 5)
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}


extension V1ReplicationTests {
    @Test("Imported IDs cannot fall back to a different Firebase path", arguments: ["legacy-id", "lowercase-uuid"])
    func importedIdentityGuard(source: String) async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let id = try collection.requireID()
            let external = source == "lowercase-uuid" ? id.uuidString.lowercased() : source
            try await ImportRecord(namespace: "legacy", kind: .collection, entityID: id, externalID: external).create(on: app.db)
            await #expect(throws: FirebaseReplicationBlocked.self) {
                try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db)
            }
            await #expect(throws: FirebaseReplicationBlocked.self) {
                try await FirebaseReplication.captureDeletion(kind: .collection, id: id, on: app.db)
            }
            try await FirebaseDocumentMapping(kind: .collection, entityID: id, documentID: external).create(on: app.db)
            #expect(try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db).root == "Collections/" + external)
        }
    }
}


extension V1ReplicationTests {
    @Test("Missing mappings park work until repair and edits do not grow a blocked backlog")
    func blockedPrerequisite() async throws {
        try await withApp { app in
            let user = User(name: "Artist", imageURL: URL(string: "https://example.com/avatar")!, color: "blue", isTeamMember: false)
            try await user.create(on: app.db)
            let id = try user.requireID()
            try await FirebaseReplication.enqueueUser(id: id, on: app.db)
            let transport = RecordingTransport()
            let worker = FirebaseReplicationWorker(database: app.db, transport: transport)
            #expect(try await worker.runOnce())
            let event = try #require(try await ReplicationOutbox.query(on: app.db).first())
            #expect(event.blockedReason == "team_mapping_required")
            #expect(try await !worker.runOnce(now: .now.addingTimeInterval(86400)))
            try await FirebaseReplication.enqueueUser(id: id, on: app.db)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
            try await FirebaseDocumentMapping(kind: .user, entityID: id, documentID: "verified-uid").create(on: app.db)
            #expect(try await worker.runOnce())
            #expect(await transport.delivered.count == 1)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
        }
    }
}


extension V1ReplicationTests {
    @Test("Oversized documents, batches and requests fail locally with repair codes")
    func publicationLimits() async throws {
        let root = "Collections/limits"
        let documents = (0..<451).map { MirrorDocument(name: root + "/Wallpapers/\($0)", fields: ["name": .string("Image")]) }
        #expect(throws: FirebaseReplicationBlocked.self) {
            try FirestoreReplicationTransport.writes(for: .init(root: root, documents: documents, childCollection: "Wallpapers"), prefix: "test")
        }
        #expect(throws: FirebaseReplicationBlocked.self) {
            try FirestoreReplicationTransport.writes(for: .init(root: root, documents: [
                .init(name: root, fields: ["name": .string(String(repeating: "x", count: 1_048_576))])
            ], childCollection: nil), prefix: "test")
        }
        let app = try await makeTestApplication()
        do {
            let server = FakeFirestoreServer()
            let transport = FirestoreReplicationTransport(client: TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { try await server.respond($0) },
                configuration: .init(projectID: "test", databaseID: "(default)", clientEmail: "unused", privateKey: "unused"),
                tokenProvider: { "offline-test-token" })
            let large = (0..<11).map { MirrorDocument(name: root + "/Wallpapers/\($0)",
                fields: ["name": .string(String(repeating: "x", count: 950_000))]) }
            await #expect(throws: FirebaseReplicationBlocked.self) {
                try await transport.reconcile(.init(root: root, documents: large, childCollection: "Wallpapers", generation: 1))
            }
            #expect(await server.commitCount == 0)
        }
        try await app.asyncShutdown()
    }
}


extension V1ReplicationTests {
    @Test("Coalescing preserves producer invalidations committed after the worker snapshot")
    func coalescingPreservesConcurrentUpdate() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let id = try collection.requireID()
            try await FirebaseReplication.enqueueCollection(id: id, on: app.db)
            let paused = PausedTransport()
            let worker = FirebaseReplicationWorker(database: app.db, transport: paused)
            let running = Task { try await worker.runOnce() }
            await paused.waitForEntry()
            do {
                collection.name = "Later canonical state"
                try await app.db.transaction { database in
                    try await collection.update(on: database)
                    try await FirebaseReplication.enqueueCollection(id: id, on: database)
                }
                await paused.resume()
                #expect(try await running.value)
            } catch {
                await paused.resume()
                _ = try? await running.value
                throw error
            }
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 1)
            let transport = RecordingTransport()
            #expect(try await FirebaseReplicationWorker(database: app.db, transport: transport).runOnce())
            #expect(await transport.delivered.first?.documents.first?.fields["name"] == .string("Later canonical state"))
        }
    }
}


extension V1ReplicationTests {
    @Test("Same-name identity merges refresh changed aggregate artist ordering")
    func sameNameAggregateMerge() async throws {
        try await withApp { app in
            let image = URL(string: "https://example.com/image")!
            let source = User(clerkID: "source-signup", name: "Same", imageURL: image, color: "blue", isTeamMember: false)
            source.id = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
            let target = User(name: "Same", imageURL: image, color: "blue", isTeamMember: false)
            target.id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            let other = User(name: "Other", imageURL: image, color: "blue", isTeamMember: false)
            other.id = UUID(uuidString: "80000000-0000-0000-0000-000000000001")!
            for user in [source, target, other] { try await user.create(on: app.db) }
            let collection = makeCollection()
            try await collection.create(on: app.db)
            for user in [source, other] {
                let wall = Wallpaper(name: "Art", imageURL: image, proxyImageURL: image, aiUse: "none", tags: [], keywords: [])
                try await wall.create(on: app.db)
                try await wall.$artists.attach(user, on: app.db)
                try await collection.$wallpapers.attach(wall, on: app.db)
            }
            try await app.db.transaction { db in
                try await DatabaseRows.lock(User.self, ids: [source.requireID(), target.requireID()], on: db)
                try await UserProfileMerge.merge(source: source, into: target, on: db)
            }
            let events = try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .collection).all()
            #expect(events.map(\.entityID) == [collection.id!])
            #expect(try await FirebaseReplication.projection(kind: .collection, id: collection.requireID(), on: app.db)
                .documents.first?.fields["artist"] == .strings(["Same", "Other"]))
        }
    }

    @Test("Nested imported wallpapers require their exact verified mapping")
    func importedWallpaperGuard() async throws {
        try await withApp { app in
            let collection = makeCollection()
            try await collection.create(on: app.db)
            let image = URL(string: "https://example.com/image")!
            let wall = Wallpaper(name: "Art", imageURL: image, proxyImageURL: image, aiUse: "none", tags: [], keywords: [])
            try await wall.create(on: app.db)
            try await collection.$wallpapers.attach(wall, on: app.db)
            let id = try wall.requireID()
            try await ImportRecord(namespace: "legacy", kind: .wallpaper, entityID: id, externalID: "legacy-image").create(on: app.db)
            await #expect(throws: FirebaseReplicationBlocked.self) {
                try await FirebaseReplication.projection(kind: .collection, id: collection.requireID(), on: app.db)
            }
            try await FirebaseDocumentMapping(kind: .wallpaper, entityID: id, documentID: "legacy-image").create(on: app.db)
            #expect(try await FirebaseReplication.projection(kind: .collection, id: collection.requireID(), on: app.db)
                .documents.last?.name.hasSuffix("/Wallpapers/legacy-image") == true)
        }
    }
}


extension V1ReplicationTests {
    @Test("Legacy identity prerequisites apply only to snapshots with authorized remote work")
    func importedNoopSnapshots() async throws {
        try await withApp { app in
            let user = User(name: "Imported", imageURL: URL(string: "https://example.com/avatar")!, color: "blue", isTeamMember: false)
            try await user.create(on: app.db)
            let userID = try user.requireID()
            try await ImportRecord(namespace: "legacy", kind: .user, entityID: userID, externalID: "firebase-auth-uid").create(on: app.db)
            #expect(try await FirebaseReplication.captureDeletion(kind: .user, id: userID, on: app.db).isEmpty)
            let collection = makeCollection()
            collection.isApproved = false
            try await collection.create(on: app.db)
            let id = try collection.requireID()
            try await ImportRecord(namespace: "legacy", kind: .collection, entityID: id, externalID: "legacy-id").create(on: app.db)
            #expect(try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db).documents.isEmpty)
            try await collection.delete(on: app.db)
            #expect(try await FirebaseReplication.projection(kind: .collection, id: id, on: app.db).documents.isEmpty)
            #expect(try await FirebaseReplication.captureDeletion(kind: .collection, id: id, on: app.db).isEmpty)
            try await user.delete(on: app.db)
            #expect(try await FirebaseReplication.projection(kind: .user, id: userID, on: app.db).documents.isEmpty)
        }
    }
}
