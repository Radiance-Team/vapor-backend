import Fluent
import Queues
import Vapor

/// Turns a vision model's free-form tags into the search terms stored for a wallpaper.
enum VisionTags {
    /// The most terms stored for one wallpaper.
    static let limit = 15

    /// The longest term stored, in characters.
    static let maxLength = 32

    /// Words excluded from tags because a term containing them would match searches without
    /// narrowing the results (`hd wallpaper`, `lock screen`).
    static let ignoredWords: Set<String> = [
        "4k", "8k", "background", "backgrounds", "hd", "homescreen", "image", "images", "ios", "iphone",
        "lockscreen", "mobile", "phone", "picture", "screen", "uhd", "wallpaper", "wallpapers",
    ]

    /// Whole terms too vague to narrow a search, while phrases such as `pixel art` stay.
    static let ignoredTerms: Set<String> = [
        "aesthetic", "art", "artwork", "dark mode", "design", "digital", "digital art", "minimalist", "modern",
    ]

    /// Normalizes the model's tags into searchable terms.
    ///
    /// - Parameter tags: Tags returned by the model, most relevant first.
    /// - Returns: Up to ``limit`` lowercase terms of one or two words, letters and numbers only, in
    ///   model order, without ignored words or terms, or any term starting a word of a longer one
    ///   (search matches word starts, so `blue sky` already answers `blue`, but `hourglass` never
    ///   answers `glass`).
    static func searchTerms(for tags: [String]) -> [String] {
        var chosen: [String] = []
        for tag in tags {
            let words = String(tag.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " })
                .split(separator: " ")
            guard (1...2).contains(words.count), !words.contains(where: { ignoredWords.contains(String($0)) }) else { continue }
            let term = words.joined(separator: " ")
            guard term.count <= maxLength, !ignoredTerms.contains(term), !chosen.contains(term) else { continue }
            chosen.append(term)
            if chosen.count >= limit { break }
        }
        return chosen.filter { term in !chosen.contains { $0 != term && " \($0)".contains(" \(term)") } }
    }
}

/// Why tagging one wallpaper or one batch failed.
enum VisionTaggingError: Error, Equatable, CustomStringConvertible {
    case thumbnailNotHosted
    case thumbnailDownloadFailed(status: UInt)
    case thumbnailUnusable
    case noTagList
    case invalidBatchName
    case noBatchAnswers
    case providerUnavailable(reason: String)

    var description: String {
        switch self {
        case .thumbnailNotHosted: "Thumbnail is not hosted on Cloudflare Images"
        case .thumbnailDownloadFailed(let status): "Thumbnail download failed with status \(status)"
        case .thumbnailUnusable: "Thumbnail is empty, over 10 MB or not an image"
        case .noTagList: "Gemini returned no tag list"
        case .invalidBatchName: "Gemini returned a batch name that is not batches/<id>"
        case .noBatchAnswers: "Gemini finished a batch without one readable answer per request"
        case .providerUnavailable(let reason): "Gemini unavailable: \(reason)"
        }
    }
}

struct VisionThumbnail: Sendable {
    let data: Data
    let mimeType: String
}

struct VisionBatchAnswer: Equatable, Sendable {
    let key: String?
    let tags: [String]?
}

enum VisionBatchOutcome: Equatable, Sendable {
    case pending
    case finished([VisionBatchAnswer])
    case failed(String)
}

/// Chooses search tags for wallpaper images through Gemini batches.
protocol VisionTaggingTransport: Sendable {
    func thumbnail(at imageURL: URL) async throws -> VisionThumbnail

    func submit(_ images: [(key: String, thumbnail: VisionThumbnail)]) async throws -> String

    func outcome(ofBatch name: String) async throws -> VisionBatchOutcome
}

struct GeminiVisionTransport<HTTPClient: Client>: VisionTaggingTransport {
    let client: HTTPClient
    let apiKey: String
    let model: String

    static var prompt: String {
        """
        This image is a device wallpaper. Describe only what it shows and ignore any text written \
        in it. List up to 15 search keywords someone would type to find \
        it: its subject, style, shapes and materials, main colors, and overall brightness or mood. \
        Use plain English words of one or two words each, most relevant first. Prefer the most \
        common word for each idea, and add one common synonym only when people search for both \
        (for example purple and violet). Leave out words that describe every wallpaper, such as \
        wallpaper or background, and keywords that only loosely apply. A few keywords, or none, \
        is fine: never stretch to reach 15.
        """
    }

    struct GenerateContentRequest: Content {
        let contents: [Contents]
        let generationConfig: GenerationConfig
    }

    struct Contents: Content {
        let parts: [Part]?
    }

    struct Part: Content {
        var inlineData: InlineData?
        var text: String?
    }

    struct InlineData: Content {
        let mimeType: String
        let data: String
    }

    struct GenerationConfig: Content {
        let temperature: Double
        let maxOutputTokens: Int
        let responseMimeType: String
        let responseSchema: ArraySchema
    }

    /// A response schema for a list of values of one type.
    struct ArraySchema: Content {
        struct ItemSchema: Content {
            let type: String
        }

        var type = "ARRAY"
        let items: ItemSchema
    }

    struct GenerateContentResponse: Content {
        let candidates: [Candidate]?
    }

    struct Candidate: Content {
        let content: Contents?
    }

    struct BatchCreateRequest: Content {
        struct Batch: Content {
            let displayName: String
            let inputConfig: InputConfig
        }

        struct InputConfig: Content {
            let requests: Requests
        }

        struct Requests: Content {
            let requests: [KeyedRequest]
        }

        struct KeyedRequest: Content {
            let request: GenerateContentRequest
            let metadata: Metadata
        }

        struct Metadata: Content {
            let key: String
        }

        let batch: Batch
    }

    struct BatchOperation: Content {
        let name: String
    }

    /// A batch status with optional state and answers because the API documents them inconsistently.
    struct BatchStatus: Content {
        struct Metadata: Content {
            let state: String?
            let output: Output?
        }

        struct Output: Content {
            let inlinedResponses: InlinedResponses?
        }

        struct InlinedResponses: Content {
            let inlinedResponses: [Item]?
        }

        struct Item: Content {
            struct ItemError: Content {
                let code: Int?
                let message: String?
            }

            struct ItemMetadata: Content {
                let key: String?
            }

            let response: GenerateContentResponse?
            let error: ItemError?
            let metadata: ItemMetadata?
        }

        let state: String?
        let metadata: Metadata?
        let response: Output?
    }

    /// Builds the request that asks Gemini for a list of search tags.
    ///
    /// - Parameters:
    ///   - image: The thumbnail bytes.
    ///   - mimeType: The thumbnail's media type, such as `image/jpeg`.
    /// - Returns: A request whose response schema is a JSON array of strings.
    static func request(image: Data, mimeType: String) -> GenerateContentRequest {
        GenerateContentRequest(
            contents: [Contents(parts: [
                Part(inlineData: InlineData(mimeType: mimeType, data: image.base64EncodedString())),
                Part(text: prompt),
            ])],
            generationConfig: GenerationConfig(
                temperature: 0,
                // Leaves room for models that think before answering.
                maxOutputTokens: 8_192,
                responseMimeType: "application/json",
                responseSchema: ArraySchema(items: .init(type: "STRING"))
            )
        )
    }

    /// Reads the tags from a Gemini response.
    ///
    /// - Parameter response: A decoded `generateContent` response.
    /// - Returns: The tags of the first candidate.
    /// - Throws: ``VisionTaggingError/noTagList`` when the response has no text or the text is not a
    ///   JSON array of strings.
    static func tags(from response: GenerateContentResponse) throws -> [String] {
        let text = (response.candidates?.first?.content?.parts ?? []).compactMap(\.text).joined()
        guard let data = text.data(using: .utf8),
              let tags = try? JSONDecoder().decode([String].self, from: data) else {
            throw VisionTaggingError.noTagList
        }
        return tags
    }

    func thumbnail(at imageURL: URL) async throws -> VisionThumbnail {
        // Only provider-hosted thumbnails may be fetched, never arbitrary stored URLs.
        guard imageURL.scheme == "https", imageURL.host?.lowercased() == "imagedelivery.net",
              imageURL.user == nil, imageURL.password == nil,
              imageURL.port == nil || imageURL.port == 443 else {
            throw VisionTaggingError.thumbnailNotHosted
        }
        let image = try await client.get(URI(string: imageURL.absoluteString),
                                         headers: ["Accept": "image/jpeg,image/png,image/webp"]) {
            $0.timeout = .seconds(15)
        }
        guard image.status == .ok else { throw VisionTaggingError.thumbnailDownloadFailed(status: image.status.code) }
        guard let bytes = image.body, bytes.readableBytes > 0, bytes.readableBytes <= 10 * 1_024 * 1_024,
              let type = image.headers.contentType, type.type == "image" else {
            throw VisionTaggingError.thumbnailUnusable
        }
        return VisionThumbnail(data: Data(bytes.readableBytesView), mimeType: "\(type.type)/\(type.subType)")
    }

    func submit(_ images: [(key: String, thumbnail: VisionThumbnail)]) async throws -> String {
        let body = BatchCreateRequest(batch: .init(displayName: "radiance-vision-tags", inputConfig: .init(
            requests: .init(requests: images.map { image in
                BatchCreateRequest.KeyedRequest(request: Self.request(image: image.thumbnail.data, mimeType: image.thumbnail.mimeType),
                      metadata: BatchCreateRequest.Metadata(key: image.key))
            })
        )))
        let endpoint = "https://generativelanguage.googleapis.com/v1beta/models/\(model):batchGenerateContent"
        let response = try await send {
            try await client.post(URI(string: endpoint), headers: ["x-goog-api-key": apiKey]) {
                $0.timeout = .seconds(120)
                try $0.content.encode(body)
            }
        }
        return try Self.validBatchName(response.content.decode(BatchOperation.self).name)
    }

    func outcome(ofBatch name: String) async throws -> VisionBatchOutcome {
        let name = try Self.validBatchName(name)
        let response = try await send(accepting: [.ok, .notFound]) {
            try await client.get(URI(string: "https://generativelanguage.googleapis.com/v1beta/\(name)"),
                                 headers: ["x-goog-api-key": apiKey]) {
                $0.timeout = .seconds(30)
            }
        }
        if response.status == .notFound { return .failed("NOT_FOUND") }
        let status = try response.content.decode(BatchStatus.self)
        let state = (status.metadata?.state ?? status.state)?.split(separator: "_").last.map(String.init)
        let answers = (status.response?.inlinedResponses?.inlinedResponses
            ?? status.metadata?.output?.inlinedResponses?.inlinedResponses ?? []).map { item in
            VisionBatchAnswer(key: item.metadata?.key, tags: try? item.response.map(Self.tags(from:)))
        }
        switch state {
        case "SUCCEEDED":
            guard !answers.isEmpty else { throw VisionTaggingError.noBatchAnswers }
            return .finished(answers)
        case "FAILED", "CANCELLED", "EXPIRED": return .failed(state ?? "")
        case "PENDING", "RUNNING": return .pending
        default: return answers.isEmpty ? .pending : .finished(answers)
        }
    }

    /// Accepts only `batches/<id>` with a plain ID, because the name becomes part of a request path.
    static func validBatchName(_ name: String) throws -> String {
        let prefix = "batches/"
        let id = name.dropFirst(prefix.count)
        guard name.hasPrefix(prefix), !id.isEmpty,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw VisionTaggingError.invalidBatchName
        }
        return name
    }

    private func send(accepting statuses: Set<HTTPStatus> = [.ok],
                      _ request: () async throws -> ClientResponse) async throws -> ClientResponse {
        let response: ClientResponse
        do {
            response = try await request()
        } catch {
            throw VisionTaggingError.providerUnavailable(reason: String(describing: error))
        }
        guard statuses.contains(response.status) else {
            throw VisionTaggingError.providerUnavailable(reason: "status \(response.status.code)")
        }
        return response
    }
}

struct VisionTaggingWorker<Transport: VisionTaggingTransport>: Sendable {
    let database: any Database
    let transport: Transport
    let logger: Logger

    func submitWaiting() async throws {
        let inFlight = try await VisionTagBatch.query(on: database).all().flatMap(\.requests).map(\.wallpaperID)
        var waiting = Wallpaper.query(on: database)
            .filter(\.$visionTagsString == nil)
        if !inFlight.isEmpty { waiting = waiting.filter(\.$id !~ inFlight) }
        let wallpapers = try await waiting
            .sort(\.$createdAt)
            .sort(\.$id)
            .field(\.$id)
            .field(\.$proxyImageURL)
            .range(..<VisionTagging.nightlyLimit)
            .all()

        var batch: [(request: VisionTagBatch.Entry, thumbnail: VisionThumbnail)] = []
        var bytes = 0
        var failedDownloads = 0
        for wallpaper in wallpapers {
            guard let id = wallpaper.id else { continue }
            let thumbnail: VisionThumbnail
            do {
                thumbnail = try await transport.thumbnail(at: wallpaper.proxyImageURL)
            } catch {
                logger.warning("Vision tagging skipped a wallpaper; it stays waiting", metadata: [
                    "wallpaper_id": .string(id.uuidString),
                    "error": .string(String(describing: error)),
                ])
                failedDownloads += 1
                if failedDownloads == VisionTagging.downloadFailureLimit {
                    logger.error("Vision tagging stopped downloading thumbnails after repeated failures")
                    break
                }
                continue
            }
            failedDownloads = 0
            if batch.count == VisionTagging.batchImageLimit || bytes + thumbnail.data.count > VisionTagging.batchByteLimit {
                guard await submit(batch) else { return }
                batch = []
                bytes = 0
            }
            batch.append((.init(wallpaperID: id, imageURL: wallpaper.proxyImageURL.absoluteString), thumbnail))
            bytes += thumbnail.data.count
        }
        _ = await submit(batch)
    }

    func collect() async throws {
        for batch in try await VisionTagBatch.query(on: database).all() {
            do {
                switch try await transport.outcome(ofBatch: batch.name) {
                case .pending:
                    continue
                case .finished(let answers):
                    try await store(answers, of: batch)
                case .failed(let state):
                    logger.warning("Vision tag batch did not finish; its wallpapers wait for the next night", metadata: [
                        "batch": .string(batch.name),
                        "state": .string(state),
                    ])
                }
                try await batch.delete(on: database)
            } catch {
                let abandoned = batch.createdAt < Date.now.addingTimeInterval(-VisionTagging.batchMaxAge)
                logger.warning("Vision tag batch could not be collected", metadata: [
                    "batch": .string(batch.name),
                    "error": .string(String(describing: error)),
                    "next": .string(abandoned ? "dropped; its wallpapers are sent again" : "trying again next hour"),
                ])
                if abandoned { try? await batch.delete(on: database) }
            }
        }
    }

    private func submit(_ batch: [(request: VisionTagBatch.Entry, thumbnail: VisionThumbnail)]) async -> Bool {
        guard !batch.isEmpty else { return true }
        let name: String
        do {
            name = try await transport.submit(batch.map { (key: $0.request.wallpaperID.uuidString, thumbnail: $0.thumbnail) })
        } catch {
            logger.error("Vision tag batch was not created; check GEMINI_API_KEY, GEMINI_VISION_MODEL and quota. Its wallpapers stay waiting", metadata: [
                "images": .string(String(batch.count)),
                "error": .string(String(describing: error)),
            ])
            return false
        }
        do {
            try await VisionTagBatch(name: name, requests: batch.map(\.request)).create(on: database)
            return true
        } catch {
            logger.error("Vision tag batch was created but not recorded; its wallpapers will be sent again", metadata: [
                "batch": .string(name),
                "error": .string(String(describing: error)),
            ])
            return false
        }
    }

    private func store(_ answers: [VisionBatchAnswer], of batch: VisionTagBatch) async throws {
        let keyed = answers.contains { $0.key != nil }
        guard keyed || answers.count == batch.requests.count else {
            throw VisionTaggingError.noBatchAnswers
        }
        for (index, answer) in answers.enumerated() {
            let entry: VisionTagBatch.Entry? = keyed
                ? batch.requests.first(where: { $0.wallpaperID.uuidString == answer.key })
                : batch.requests[index]
            guard let entry, let tags = answer.tags, let imageURL = URL(string: entry.imageURL) else { continue }
            try await database.transaction { db in
                try await DatabaseRows.lock(Wallpaper.self, id: entry.wallpaperID, on: db)
                guard let wallpaper = try await Wallpaper.query(on: db)
                    .filter(\.$id == entry.wallpaperID)
                    .filter(\.$visionTagsString == nil)
                    .filter(\.$proxyImageURL == imageURL)
                    .first() else { return }
                try await Wallpaper.query(on: db).filter(\.$id == entry.wallpaperID)
                    .set(\.$lastUpdateDate, to: wallpaper.lastUpdateDate)
                    .set(\.$visionTagsString, to: StringBackedList.serialize(VisionTags.searchTerms(for: tags)))
                    .update()
            }
        }
    }
}

struct VisionBatchSubmitJob<Transport: VisionTaggingTransport>: AsyncScheduledJob {
    let worker: VisionTaggingWorker<Transport>

    func run(context: QueueContext) async throws {
        try await worker.submitWaiting()
    }
}

struct VisionBatchCollectJob<Transport: VisionTaggingTransport>: AsyncScheduledJob {
    let worker: VisionTaggingWorker<Transport>

    func run(context: QueueContext) async throws {
        // Query updates skip the model middleware that invalidates the public read cache.
        try await context.application.publicDatabaseReadCache.withWrite { try await worker.collect() }
    }
}

enum VisionTagging {
    /// The maximum number of wallpapers in a nightly submission, sized to cover the full catalog.
    static let nightlyLimit = 5_000

    static let batchImageLimit = 500

    static let downloadFailureLimit = 20

    static let batchMaxAge: TimeInterval = 3 * 86_400

    /// The maximum raw image bytes per batch, leaving room for base64's extra third under Gemini's 20 MB inline limit.
    static let batchByteLimit = 10 * 1_024 * 1_024

    /// Installs vision tagging for an application.
    ///
    /// - Parameter app: The application whose scheduler submits and collects the batches.
    /// - Note: Testing applications and applications without `GEMINI_API_KEY` do not install it.
    ///   Untagged wallpapers stay waiting and are tagged once a key is configured.
    static func configure(_ app: Application) {
        guard app.environment != .testing else { return }
        guard let apiKey = Environment.get("GEMINI_API_KEY"), !apiKey.isEmpty else {
            app.logger.warning("Vision tagging disabled: GEMINI_API_KEY is missing; wallpapers stay waiting")
            return
        }
        let model = Environment.get("GEMINI_VISION_MODEL") ?? "gemini-3.8-flash"
        guard !model.isEmpty, model.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) }) else {
            app.logger.error("Vision tagging disabled: GEMINI_VISION_MODEL is not a model ID")
            return
        }
        let hour = Environment.get("VISION_TAGS_HOUR").flatMap(Int.init) ?? 3
        guard (0..<24).contains(hour) else {
            app.logger.error("Vision tagging disabled: VISION_TAGS_HOUR must be 0 to 23 (UTC)")
            return
        }
        install(client: app.client, apiKey: apiKey, model: model, hour: hour, on: app)
    }

    /// Schedules the submission and collection jobs.
    private static func install<HTTPClient: Client>(client: HTTPClient, apiKey: String, model: String,
                                                     hour: Int, on app: Application) {
        let worker = VisionTaggingWorker(database: app.db,
                                         transport: GeminiVisionTransport(client: client, apiKey: apiKey, model: model),
                                         logger: app.logger)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        app.queues.schedule(VisionBatchSubmitJob(worker: worker)).using(utc).daily().at(.init(integerLiteral: hour), 0)
        app.queues.schedule(VisionBatchCollectJob(worker: worker)).using(utc).hourly().at(30)
    }
}
