import Foundation
import NIOCore
import Vapor

/// A preview render for one wallpaper in one format.
struct OGJob: Sendable {
    let collectionId: String
    let wallpaperId: String
    let format: String
}

/// One item in a batch render request to the engine's /api/og/batch endpoint.
struct OGBatchItem: Content {
    let wallpaperId: String
    let format: String
}

/// The JSON body sent to the batch endpoint.
struct OGBatchRequest: Content {
    let collectionId: String
    let items: [OGBatchItem]
}

struct OGBatchResponse: Content {
    enum Status: String, Content {
        case rendered
        case cached
        case failed
    }

    struct Result: Content {
        let wallpaperId: String
        let format: String
        let status: Status
    }

    let results: [Result]
}

struct OGPreviewEngine: Sendable {
    let token: String
    let engineURL: String

    /// Nil when `OG_GEN_TOKEN` is absent or empty.
    static func fromEnvironment() -> OGPreviewEngine? {
        guard let token = Environment.get("OG_GEN_TOKEN"), !token.isEmpty else { return nil }
        return OGPreviewEngine(token: token, engineURL: Environment.get("OG_ENGINE_URL") ?? OGGenerationController.defaultEngineURL)
    }
}

/// Sends chunks sequentially, with up to five total attempts per failed batch.
enum OGGenerationRunner {
    static let maxAttempts = 5
    static let chunkSize = 6

    /// Sends a list of preview jobs to the configured rendering engine.
    ///
    /// - Parameters:
    ///   - jobs: Jobs from one collection, in delivery order.
    ///   - token: The engine's server-side authentication token.
    ///   - engineURL: The engine URL, with or without its `/batch` suffix.
    ///   - app: The application providing the HTTP client.
    ///   - logger: The logger used to report delivery outcomes.
    /// - Important: Completion means attempts finished, not that every image rendered.
    ///   Failed batches are logged. Jobs are not persisted and separate calls have no shared rate limit.
    static func run(jobs: [OGJob], token: String, engineURL: String, app: Application, logger: Logger) async {
        let batchURL = batchURL(for: engineURL)
        let chunks = makeChunks(jobs)
        for chunk in chunks {
            await processChunk(chunk, token: token, batchURL: batchURL, app: app, logger: logger)
        }
        logger.info("Finished OG generation: \(jobs.count) job(s) in \(chunks.count) chunk(s)")
    }

    static func batchURL(for engineURL: String) -> String {
        engineURL.hasSuffix("/batch") ? engineURL : engineURL + "/batch"
    }

    /// Groups preview jobs into ordered batches of at most six items.
    ///
    /// - Parameter jobs: Jobs in the desired delivery order.
    /// - Returns: Contiguous batches, or an empty array when there are no jobs.
    static func makeChunks(_ jobs: [OGJob]) -> [[OGJob]] {
        guard chunkSize > 0 else { return jobs.isEmpty ? [] : [jobs] }
        var chunks: [[OGJob]] = []
        var i = 0
        while i < jobs.count {
            chunks.append(Array(jobs[i..<min(i + chunkSize, jobs.count)]))
            i += chunkSize
        }
        return chunks
    }

    /// Sends one preview batch with up to five total attempts.
    ///
    /// - Parameters:
    ///   - chunk: The jobs for one collection, with no request made if the batch is empty.
    ///   - token: The engine's server-side authentication token.
    ///   - batchURL: The complete batch endpoint URL.
    ///   - app: The application providing the HTTP client.
    ///   - logger: The logger used to report attempts and failures.
    ///   - deadline: Optional cutoff for starting new attempts. Request timeouts and retry delays use the remaining time.
    /// - Returns: The engine's per-item results after HTTP 200 (empty when its body is unreadable), otherwise nil.
    /// - Important: Delivery failures are logged rather than thrown. HTTP 200, redirects,
    ///   and HTTP 400/401 end the batch without further attempts.
    @discardableResult
    static func processChunk(_ chunk: [OGJob], token: String, batchURL: String, app: Application, logger: Logger,
                             deadline: ContinuousClock.Instant? = nil) async -> [OGBatchResponse.Result]? {
        guard let collectionId = chunk.first?.collectionId else { return nil }
        var headers = HTTPHeaders()
        headers.add(name: "X-OG-Token", value: token)
        let payload = OGBatchRequest(
            collectionId: collectionId,
            items: chunk.map { OGBatchItem(wallpaperId: $0.wallpaperId, format: $0.format) }
        )

        var attempt = 1
        while attempt <= maxAttempts {
            if let deadline, ContinuousClock.now >= deadline {
                logger.error("OG batch reached its deadline for \(collectionId)")
                return nil
            }
            var retryAfter: Double? = nil
            do {
                let timeout = deadline.map { TimeAmount.nanoseconds(Self.nanoseconds(until: $0)) }
                var clientRequest = ClientRequest(method: .POST, url: URI(string: batchURL), headers: headers, timeout: timeout)
                try clientRequest.content.encode(payload)
                let response = try await app.client.send(clientRequest)
                let code = response.status.code
                switch outcome(forStatus: code) {
                case .done:
                    logger.info("OG batch ok: \(chunk.count) item(s) for \(collectionId)")
                    guard let batch = try? response.content.decode(OGBatchResponse.self) else {
                        logger.warning("OG batch response is unreadable for \(collectionId)")
                        return []
                    }
                    return batch.results
                case .fallback:
                    logger.warning("OG batch fallback (\(code)) for \(collectionId) — no retry")
                    return nil
                case .rejected:
                    logger.error("OG batch rejected (\(code)) for \(collectionId) — no retry")
                    return nil
                case .retry:
                    if let header = response.headers.first(name: "Retry-After"), let value = Double(header) {
                        retryAfter = value
                    }
                    logger.warning("OG batch attempt \(attempt)/\(maxAttempts) failed (\(code)) for \(collectionId)\(retryAfter.map { " — retry after \($0)s" } ?? "")")
                }
            } catch {
                logger.warning("OG batch attempt \(attempt)/\(maxAttempts) network error for \(collectionId): \(error)")
            }

            if attempt < maxAttempts {
                var seconds = Self.retryDelay(retryAfter: retryAfter, attempt: attempt)
                if let deadline { seconds = min(seconds, Double(Self.nanoseconds(until: deadline)) / 1_000_000_000) }
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
            attempt += 1
        }
        logger.error("OG batch gave up after \(maxAttempts) attempts for \(collectionId)")
        return nil
    }

    private static func nanoseconds(until deadline: ContinuousClock.Instant) -> Int64 {
        let (seconds, attoseconds) = ContinuousClock.now.duration(to: deadline).components
        return max(seconds * 1_000_000_000 + attoseconds / 1_000_000_000, 0)
    }

    /// How a renderer response affects the batch.
    enum OGOutcome: Equatable {
        case done       // 200
        case fallback   // 3xx: stop
        case rejected   // 400/401: stop
        case retry      // All other statuses: retry
    }

    /// Classifies a rendering-engine status for retry decisions.
    ///
    /// - Parameter code: The engine's HTTP status code.
    /// - Returns: Success for 200, a nonretrying fallback for redirects, rejection for 400/401,
    ///   and retry for every other status.
    static func outcome(forStatus code: UInt) -> OGOutcome {
        switch code {
        case 200: return .done
        case 300..<400: return .fallback
        case 400, 401: return .rejected
        default: return .retry
        }
    }

    /// Chooses a bounded wait before the next preview attempt.
    ///
    /// - Parameters:
    ///   - retryAfter: A numeric `Retry-After` value, when supplied by the engine.
    ///   - attempt: The attempt that just failed, using the initial fallback for values below one.
    /// - Returns: Seconds in `0...60`, using exponential fallback if the value is absent or nonfinite.
    static func retryDelay(retryAfter: Double?, attempt: Int) -> Double {
        let fallback = pow(2.0, Double(min(max(attempt - 1, 0), 6)))
        guard let retryAfter, retryAfter.isFinite else { return min(fallback, 60) }
        return min(max(retryAfter, 0), 60)
    }
}

extension Application {
    private struct OGPreviewEngineKey: StorageKey {
        typealias Value = OGPreviewEngine
    }

    /// Nil disables automatic previews.
    var ogPreviewEngine: OGPreviewEngine? {
        get { storage[OGPreviewEngineKey.self] }
        set { storage[OGPreviewEngineKey.self] = newValue }
    }
}
