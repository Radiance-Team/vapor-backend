import Fluent
import Foundation
import Queues
import Vapor

/// Renders previews for committed collection publications and announces them through an optional Discord webhook.
enum DiscordPublicationNotifier {
    static let mentionedRoleID = "1396920489133215845"
    /// Time budget for the initial cover preview attempt and its retries.
    static let coverPreviewWaitLimit: Duration = .seconds(600)

    /// Queues preview rendering or Discord delivery for an approved collection with wallpapers.
    /// Returns without queueing when neither Discord delivery nor preview rendering is available.
    ///
    /// - Parameters:
    ///   - collection: The saved collection with its credited artists and wallpapers.
    ///   - ping: Whether the announcement includes the Discord role mention.
    ///   - app: The application that contains the webhook and preview engine configuration.
    ///   - database: The database connection used to insert the job.
    /// - Throws: An error if the job cannot be encoded or stored.
    /// - Important: Use the publication transaction so the job commits or rolls back with the collection.
    static func enqueue(_ collection: WallpaperCollectionDTOV1, ping: Bool = true,
                        app: Application, on database: any Database) async throws {
        guard collection.isApproved == true, let id = collection.id,
              let wallpapers = collection.wallpapers, !wallpapers.isEmpty else { return }
        let wallpaperIDs = wallpapers.compactMap(\.id)
        let announces = webhookEndpoint(app, logger: database.logger) != nil
        guard announces || (app.ogPreviewEngine != nil && !wallpaperIDs.isEmpty) else { return }
        let announcement = PublicationAnnouncement(collectionID: id, wallpaperIDs: wallpaperIDs,
                                                   message: announces ? payload(collection, ping: ping) : nil)
        try await PublicationAnnouncements.enqueue(announcement, on: database)
    }

    /// Tries to render the cover before sending the Discord message so the link preview can show it.
    /// Processes the remaining previews afterward, including the cover if it is still pending.
    ///
    /// - Throws: `PublicationAnnouncementError.serverStopping` if shutdown has begun at the pre-delivery check,
    ///   or a database error if the claim fails.
    static func announce(_ announcement: PublicationAnnouncement, app: Application, logger: Logger,
                         isStopping: () -> Bool) async throws {
        let id = announcement.collectionID
        let collectionID = id.uuidString
        let engine = app.ogPreviewEngine
        let jobs = announcement.wallpaperIDs.map {
            OGJob(collectionId: collectionID, wallpaperId: $0.uuidString, format: "landscape")
        }
        var remaining = Array(jobs.dropFirst())
        if let engine, let cover = jobs.first {
            let results = await OGGenerationRunner.processChunk(
                [cover], token: engine.token, batchURL: OGGenerationRunner.batchURL(for: engine.engineURL),
                app: app, logger: logger, deadline: .now + coverPreviewWaitLimit
            )
            if !coverIsReady(results, cover: cover) {
                logger.warning("Cover preview is not ready; announcing without it", metadata: [
                    "collection_id": .string(collectionID)
                ])
                remaining.insert(cover, at: 0)
            }
        }
        guard !isStopping() else { throw PublicationAnnouncementError.serverStopping }
        if let message = announcement.message, let endpoint = webhookEndpoint(app, logger: logger) {
            if try await claimNotification(for: id, on: app.db) {
                await deliver(message, to: endpoint, for: id, app: app, logger: logger)
            }
        }
        if let engine {
            let batchURL = OGGenerationRunner.batchURL(for: engine.engineURL)
            for chunk in OGGenerationRunner.makeChunks(remaining) {
                await OGGenerationRunner.processChunk(chunk, token: engine.token, batchURL: batchURL, app: app, logger: logger)
            }
        }
    }

    /// True only when the engine reports the cover as rendered or cached.
    static func coverIsReady(_ results: [OGBatchResponse.Result]?, cover: OGJob) -> Bool {
        results?.contains {
            $0.wallpaperId == cover.wallpaperId && $0.format == cover.format && $0.status != .failed
        } ?? false
    }

    private static func webhookEndpoint(_ app: Application, logger: Logger) -> String? {
        guard let configuredURL = app.discordPublicationWebhookURL?
                .trimmingCharacters(in: .whitespacesAndNewlines), !configuredURL.isEmpty else { return nil }
        guard var url = URLComponents(string: configuredURL), url.scheme == "https", url.host != nil else {
            logger.warning("Discord publication webhook URL is invalid")
            return nil
        }
        var query = (url.queryItems ?? []).filter { $0.name != "wait" }
        query.append(URLQueryItem(name: "wait", value: "true"))
        url.queryItems = query
        return url.string
    }

    private static func deliver(_ message: Payload, to endpoint: String, for id: UUID,
                                app: Application, logger: Logger) async {
        let collectionID = id.uuidString
        do {
            var request = ClientRequest(method: .POST, url: URI(string: endpoint), timeout: .seconds(5))
            try request.content.encode(message)
            let response = try await app.client.send(request)
            if !(200..<300).contains(response.status.code) {
                logger.warning("Discord publication notification failed", metadata: [
                    "collection_id": .string(collectionID),
                    "status": .string(String(response.status.code))
                ])
            }
        } catch {
            // Transport errors may contain the secret webhook URL. Do not log their text.
            logger.warning("Discord publication notification could not be delivered", metadata: [
                "collection_id": .string(collectionID)
            ])
        }
    }

    /// Clears an approved collection's notification flag in a transaction to reserve one delivery attempt.
    ///
    /// - Parameters:
    ///   - id: The collection to claim for delivery.
    ///   - database: The database containing the committed publication.
    /// - Returns: True for the single caller that clears the flag, or false for missing,
    ///   unpublished, already claimed, or opted-out collections.
    /// - Throws: A database error.
    /// - Note: The claim is committed before the webhook request. A failed delivery still consumes the flag.
    static func claimNotification(for id: UUID, on database: any Database) async throws -> Bool {
        try await database.transaction { db in
            try await DatabaseRows.lock(WallpaperCollection.self, id: id, on: db)
            guard let state = try await NotificationState.find(id, on: db),
                  state.isApproved, state.shouldSendPublicationNotification else { return false }
            state.shouldSendPublicationNotification = false
            try await state.save(on: db)
            return true
        }
    }

    /// Updates notification eligibility without changing catalog timestamps.
    private final class NotificationState: Model, @unchecked Sendable {
        static let schema = WallpaperCollection.schema

        @ID var id: UUID?
        @Field(key: "is_approved") var isApproved: Bool
        @Field(key: "should_send_publication_notification") var shouldSendPublicationNotification: Bool

        init() {}
    }

    /// Builds an announcement with artist credit, optional description, and a public collection link.
    ///
    /// - Parameters:
    ///   - collection: The collection metadata and credited artists.
    ///   - ping: Whether to include the Discord role mention line.
    /// - Returns: A message within Discord's content limit, or nil when the collection has no ID.
    ///   Only the specified role can be mentioned. The bare link allows a website preview.
    static func payload(_ collection: WallpaperCollectionDTOV1, ping: Bool = true) -> Payload? {
        guard let id = collection.id else { return nil }
        let link = "https://app.radiancewallpapers.com/collection?collectionId=" + id.uuidString.lowercased()
        let badge = collection.isExclusive ? " **<:Radiance_app:1473902560984436756> Radiance Original**" : ""
        let names = collection.artists.map(\.name).sorted()
        let credit: String
        switch names.count {
        case 0: credit = "Unknown artist"
        case 1: credit = names[0]
        case 2: credit = names.joined(separator: " and ")
        default: credit = names.dropLast().joined(separator: ", ") + ", and " + names[names.count - 1]
        }
        let mention = ping ? "<@&\(mentionedRoleID)>\n" : ""
        let heading = mention + limited(collection.name, to: 256) + badge
            + "\nby " + limited(credit, to: 512)
        let description = (collection.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = "\n\n" + link
        // Reserve the mention, badge, credit, and URL before truncating the description.
        let available = 2000 - heading.utf16.count - suffix.utf16.count - 2
        let body = description.isEmpty ? "" : "\n\n" + limited(description, to: available)
        return Payload(content: heading + body + suffix)
    }

    /// Bounds UTF-16 length without splitting a Unicode scalar.
    private static func limited(_ value: String, to limit: Int) -> String {
        var result = ""
        var length = 0
        for scalar in value.unicodeScalars {
            let width = scalar.value > 0xFFFF ? 2 : 1
            guard length + width <= limit else { break }
            result.unicodeScalars.append(scalar)
            length += width
        }
        return result
    }

    struct Payload: Content {
        let content: String
        var allowedMentions = AllowedMentions()

        enum CodingKeys: String, CodingKey {
            case content
            case allowedMentions = "allowed_mentions"
        }
    }

    struct AllowedMentions: Content {
        var parse: [String] = []
        var roles: [String] = [DiscordPublicationNotifier.mentionedRoleID]
    }
}

extension Application {
    private struct DiscordPublicationWebhookKey: StorageKey {
        typealias Value = String
    }

    var discordPublicationWebhookURL: String? {
        get { storage[DiscordPublicationWebhookKey.self] }
        set { storage[DiscordPublicationWebhookKey.self] = newValue }
    }
}
