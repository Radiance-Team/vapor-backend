import Foundation
import Vapor

/// Serves the preview-generation relay for signed-in users.
struct OGGenerationController: RouteCollection {
    /// Formats accepted by this relay.
    static let allowedFormats: Set<String> = ["landscape", "portrait", "story"]
    /// The default engine endpoint, which can be overridden with `OG_ENGINE_URL` for tests or mocks.
    static let defaultEngineURL = "https://app.radiancewallpapers.com/api/og"
    /// Maximum number of nonempty wallpaper IDs accepted per request.
    static let maxWallpapersPerRequest = 500

    func boot(routes: any RoutesBuilder) throws {
        routes.grouped(Authenticator(), User.guardMiddleware()).post("generate-og", use: generate)
    }

    /// POST /v1/generate-og Queues OG mockup generation for wallpapers.
    ///
    /// ## Request Body (JSON)
    /// - `collectionId`: Firestore collection ID (required)
    /// - `wallpaperIds`: Firestore wallpaper IDs to generate for (required, non-empty)
    /// - `formats`: optional list of `landscape` | `portrait` | `story` (defaults to `["landscape"]`)
    ///
    /// Responds **202 Accepted** and performs generation in the background.
    /// Returns 401 without a signed-in user, 503 if the engine is not configured, or 400 if more than 500 nonempty wallpaper IDs are supplied.
    ///
    /// - Parameter req: The HTTP request containing the JSON body.
    /// - Returns: HTTP 202 response containing ``GenerateOGResponseV1`` with the number of queued jobs.
    /// - Important: No ownership check or durable queue is provided. Completion is not guaranteed.
    @Sendable
    func generate(req: Request) async throws -> Response {
        let payload = try req.content.decode(GenerateOGRequestV1.self)

        guard !payload.collectionId.isEmpty else {
            throw Abort(.badRequest, reason: "collectionId is required")
        }
        let wallpaperIds = payload.wallpaperIds.filter { !$0.isEmpty }
        guard !wallpaperIds.isEmpty else {
            throw Abort(.badRequest, reason: "wallpaperIds is required")
        }
        guard wallpaperIds.count <= Self.maxWallpapersPerRequest else {
            throw Abort(.badRequest, reason: "Too many wallpapers in one request (max \(Self.maxWallpapersPerRequest))")
        }

        let formats = Self.resolveFormats(payload.formats)
        guard !formats.isEmpty else {
            throw Abort(.badRequest, reason: "No valid format. Allowed: landscape, portrait, story")
        }

        guard let token = Environment.get("OG_GEN_TOKEN"), !token.isEmpty else {
            req.logger.error("OG_GEN_TOKEN is not configured; cannot generate OG mockups")
            throw Abort(.serviceUnavailable, reason: "Preview generation is temporarily unavailable")
        }
        let engineURL = Environment.get("OG_ENGINE_URL") ?? Self.defaultEngineURL

        // Build the flat list of (wallpaper x format) jobs. The task below
        // retains only sendable jobs and application services.
        let jobs = Self.makeJobs(collectionId: payload.collectionId, wallpaperIds: Self.removingDuplicates(from: wallpaperIds), formats: formats)

        let app = req.application
        let logger = req.logger
        logger.info("Queueing \(jobs.count) OG generation job(s) for collection \(payload.collectionId)")

        // Fire-and-forget: return now, keep working after the response is sent.
        Task {
            await OGGenerationRunner.run(jobs: jobs, token: token, engineURL: engineURL, app: app, logger: logger)
        }

        let response = Response(status: .accepted)
        try response.content.encode(GenerateOGResponseV1(queued: jobs.count))
        return response
    }

    /// Applies the default (`landscape`) and keeps only engine-supported formats.
    ///
    /// - Parameter requested: The requested format names, defaulting to landscape if the array is absent or empty.
    /// - Returns: Supported formats in input order, without duplicates. A nonempty all-invalid list returns an empty array.
    static func resolveFormats(_ requested: [String]?) -> [String] {
        let effective = requested.flatMap { $0.isEmpty ? nil : $0 } ?? ["landscape"]
        return removingDuplicates(from: effective.filter { allowedFormats.contains($0) })
    }

    private static func removingDuplicates(from values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    /// Expands wallpapers and formats into the flat job list.
    ///
    /// - Parameters:
    ///   - collectionId: The collection ID shared by all jobs.
    ///   - wallpaperIds: Wallpaper IDs in the requested order.
    ///   - formats: Format names for each wallpaper.
    /// - Returns: Jobs ordered by wallpaper, then format, including duplicate input values.
    static func makeJobs(collectionId: String, wallpaperIds: [String], formats: [String]) -> [OGJob] {
        var jobs: [OGJob] = []
        for wallpaperId in wallpaperIds {
            for format in formats {
                jobs.append(OGJob(collectionId: collectionId, wallpaperId: wallpaperId, format: format))
            }
        }
        return jobs
    }
}
