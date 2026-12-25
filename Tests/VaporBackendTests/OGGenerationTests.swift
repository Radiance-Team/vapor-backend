@testable import VaporBackend
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Preview generation", .serialized)
struct OGGenerationTests {
    @Test("Signed-in requests queue supported formats and deliver every wallpaper-format pair",
          arguments: [nil, [], ["portrait", "story"], ["portrait", "unsupported"]] as [[String]?])
    func acceptedRequests(formats: [String]?) async throws {
        try await withApp { app, engine in
            let ids = ["one", "two", "three", "four", ""]
            let expectedFormats = formats == nil || formats?.isEmpty == true ? ["landscape"]
                : formats!.filter { $0 != "unsupported" }
            let expectedItems = ids.filter { !$0.isEmpty }.flatMap { id in
                expectedFormats.map { "\(id):\($0)" }
            }
            try await app.testing().test(.POST, "v1/generate-og", beforeRequest: {
                $0.headers.add(name: "X-Test-User", value: "member")
                try $0.content.encode(GenerateOGRequestV1(collectionId: "collection/with spaces", wallpaperIds: ids, formats: formats))
            }, afterResponse: { response async throws in
                #expect(response.status == .accepted)
                #expect(try response.content.decode(GenerateOGResponseV1.self).queued == expectedItems.count)
                #expect(!response.body.string.contains("test-token"))
            })
            try await engine.waitForItems(expectedItems.count)
            let requests = await engine.requests
            let batches = try requests.map { try $0.content.decode(OGBatchRequest.self) }
            #expect(batches.allSatisfy { $0.collectionId == "collection/with spaces" })
            #expect(batches.allSatisfy { !$0.items.isEmpty && $0.items.count <= 6 })
            #expect(batches.flatMap(\.items).map { "\($0.wallpaperId):\($0.format)" } == expectedItems)
            #expect(requests.allSatisfy { $0.method == .POST && $0.url.string == "https://engine.example.test/og/batch" })
            #expect(requests.allSatisfy { $0.headers.first(name: "X-OG-Token") == "test-token" })
        }
    }

    @Test("Invalid requests and missing configuration do not contact the renderer")
    func rejectedRequests() async throws {
        try await withApp { app, engine in
            for payload in [
                GenerateOGRequestV1(collectionId: "", wallpaperIds: ["one"], formats: nil),
                GenerateOGRequestV1(collectionId: "collection", wallpaperIds: [], formats: nil),
                GenerateOGRequestV1(collectionId: "collection", wallpaperIds: [""], formats: nil),
                GenerateOGRequestV1(collectionId: "collection", wallpaperIds: ["one"], formats: ["unsupported"]),
                GenerateOGRequestV1(collectionId: "collection", wallpaperIds: Array(repeating: "one", count: 501), formats: nil)
            ] {
                try await app.testing().test(.POST, "v1/generate-og", beforeRequest: {
                    $0.headers.add(name: "X-Test-User", value: "member")
                    try $0.content.encode(payload)
                }, afterResponse: { #expect($0.status == .badRequest) })
            }
            setenv("OG_GEN_TOKEN", "", 1)
            try await app.testing().test(.POST, "v1/generate-og", beforeRequest: {
                $0.headers.add(name: "X-Test-User", value: "member")
                try $0.content.encode(GenerateOGRequestV1(collectionId: "collection", wallpaperIds: ["one"], formats: nil))
            }, afterResponse: { #expect($0.status == .serviceUnavailable) })
            #expect(await engine.requests.isEmpty)
        }
    }

    @Test("Repeated wallpapers and formats are queued once")
    func repeatedInput() async throws {
        try await withApp { app, engine in
            try await app.testing().test(.POST, "v1/generate-og", beforeRequest: {
                $0.headers.add(name: "X-Test-User", value: "member")
                try $0.content.encode(GenerateOGRequestV1(collectionId: "collection", wallpaperIds: ["one", "two", "one"], formats: ["story", "portrait", "story"]))
            }, afterResponse: { response async throws in
                #expect(try response.content.decode(GenerateOGResponseV1.self).queued == 4)
            })
            try await engine.waitForItems(4)
        }
    }

    @Test("Requests without a signed-in user do not contact the renderer")
    func anonymousRequests() async throws {
        try await withApp { app, engine in
            try await app.testing().test(.POST, "v1/generate-og", beforeRequest: {
                try $0.content.encode(GenerateOGRequestV1(collectionId: "collection", wallpaperIds: ["one"], formats: nil))
            }, afterResponse: { #expect($0.status == .unauthorized) })
            #expect(await engine.requests.isEmpty)
        }
    }

    @Test("The request limit accepts exactly 500 nonempty wallpaper IDs")
    func requestLimit() async throws {
        try await withApp { app, engine in
            let ids = (1...500).map(String.init) + [""]
            try await app.testing().test(.POST, "v1/generate-og", beforeRequest: {
                $0.headers.add(name: "X-Test-User", value: "member")
                try $0.content.encode(GenerateOGRequestV1(collectionId: "collection/with spaces", wallpaperIds: ids, formats: nil))
            }, afterResponse: { response async throws in
                #expect(response.status == .accepted)
                #expect(try response.content.decode(GenerateOGResponseV1.self).queued == 500)
            })
            try await engine.waitForItems(500)
            let batches = try await engine.requests.map { try $0.content.decode(OGBatchRequest.self) }
            #expect(batches.flatMap(\.items).map(\.wallpaperId) == Array(ids.prefix(500)))
        }
    }

    @Test("Success, redirect fallback, and permanent rejection stop delivery after one attempt",
          arguments: [HTTPStatus.ok, .found, .badRequest, .unauthorized])
    func terminalResponses(status: HTTPStatus) async throws {
        try await withApp { app, engine in
            await engine.respond(with: [status])
            await deliver(on: app)
            #expect(await engine.requests.count == 1)
        }
    }

    @Test("Transient failures retry the same payload and stop on success or the attempt limit",
          arguments: [HTTPStatus.tooManyRequests, .badGateway], [true, false])
    func retries(status: HTTPStatus, recovers: Bool) async throws {
        try await withApp { app, engine in
            await engine.respond(with: recovers ? [status, .ok] : [status])
            await deliver(on: app)
            let requests = await engine.requests
            #expect(requests.count == (recovers ? 2 : 5))
            for request in requests {
                let payload = try request.content.decode(OGBatchRequest.self)
                #expect(payload.collectionId == "collection")
                #expect(payload.items.map(\.wallpaperId) == ["one"])
                #expect(payload.items.map(\.format) == ["story"])
            }
        }
    }

    @Test("A passed deadline sends nothing, and a pending one bounds the request timeout")
    func deadlines() async throws {
        try await withApp { app, engine in
            let jobs = [OGJob(collectionId: "collection", wallpaperId: "one", format: "landscape")]
            let url = "https://engine.example.test/og/batch"
            let expired = await OGGenerationRunner.processChunk(jobs, token: "test-token", batchURL: url, app: app,
                                                                logger: app.logger, deadline: .now)
            #expect(expired == nil)
            #expect(await engine.requests.isEmpty)
            let delivered = await OGGenerationRunner.processChunk(jobs, token: "test-token", batchURL: url, app: app,
                                                                  logger: app.logger, deadline: .now + .seconds(600))
            #expect(delivered != nil)
            let timeout = try #require(await engine.requests.first?.timeout)
            #expect(timeout > .seconds(590) && timeout <= .seconds(600))
        }
    }

    @Test("Malformed Retry-After values remain finite and bounded")
    func retryDelayBounds() {
        #expect(OGGenerationRunner.retryDelay(retryAfter: -1, attempt: 1) == 0)
        #expect(OGGenerationRunner.retryDelay(retryAfter: 120, attempt: 1) == 60)
        #expect(OGGenerationRunner.retryDelay(retryAfter: .infinity, attempt: 1) == 1)
        #expect(OGGenerationRunner.retryDelay(retryAfter: .nan, attempt: 2) == 2)
    }

    private func deliver(on app: Application) async {
        await OGGenerationRunner.run(jobs: [.init(collectionId: "collection", wallpaperId: "one", format: "story")],
                                    token: "test-token", engineURL: "https://engine.example.test/og/batch",
                                    app: app, logger: app.logger)
    }

    private func withApp(_ test: (Application, PreviewEngine) async throws -> Void) async throws {
        let names = ["OG_GEN_TOKEN", "OG_ENGINE_URL"]
        let previous = names.map { Environment.get($0) }
        setenv("OG_GEN_TOKEN", "test-token", 1)
        setenv("OG_ENGINE_URL", "https://engine.example.test/og", 1)
        defer {
            for (name, value) in zip(names, previous) {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        }
        let app = try await makeTestApplication()
        let engine = PreviewEngine()
        app.clients.use { app in TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { try await engine.send($0) } }
        do {
            app.middleware.use(SignedInUser())
            try routes(app)
            try await test(app, engine)
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}

private struct SignedInUser: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        if request.headers.contains(name: "X-Test-User") {
            request.auth.login(User(clerkID: "user_member", name: "Member", imageURL: URL(string: "https://example.com/member.png")!, color: "blue"))
        }
        return try await next.respond(to: request)
    }
}

private actor PreviewEngine {
    var requests: [ClientRequest] = []
    private var statuses: [HTTPStatus] = [.ok]
    private var itemCount = 0

    func respond(with statuses: [HTTPStatus]) { self.statuses = statuses }

    func send(_ request: ClientRequest) throws -> ClientResponse {
        requests.append(request)
        itemCount += try request.content.decode(OGBatchRequest.self).items.count
        let status = statuses.count > 1 ? statuses.removeFirst() : statuses[0]
        return .init(status: status, headers: ["Retry-After": "0"])
    }

    func waitForItems(_ count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while itemCount < count {
            guard ContinuousClock.now < deadline else { throw Abort(.requestTimeout) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
