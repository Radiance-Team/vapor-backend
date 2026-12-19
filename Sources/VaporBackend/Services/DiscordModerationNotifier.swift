import Foundation
import Vapor

/// Background notifications, sent only after a submission transaction commits.
enum DiscordModerationNotifier {
    static let dashboardURL = "https://upload.radiancewallpapers.com/admin/queue"

    /// Schedules a moderation notification for a nonempty pending submission.
    ///
    /// - Parameters:
    ///   - collection: The saved pending collection and its preview wallpapers.
    ///   - submitter: The profile submitting the collection.
    ///   - resubmitted: Whether this is a resubmission rather than a new submission.
    ///   - req: The request whose application contains the webhook configuration.
    /// - Important: Call only after the submission commits. Delivery runs in the background
    ///   with a five-second timeout. Failures are logged without retrying. Missing configuration sends nothing.
    static func notify(
        _ collection: WallpaperCollectionDTOV1, submitter: User, resubmitted: Bool, req: Request
    ) {
        guard collection.isApproved == false, collection.reviewState == .pending,
              let wallpapers = collection.wallpapers, !wallpapers.isEmpty,
              let configuredURL = req.application.discordModerationWebhookURL,
              !configuredURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard var url = URLComponents(string: configuredURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host != nil else {
            req.logger.warning("Discord moderation webhook URL is invalid")
            return
        }
        // Discord requires this flag for link buttons on ordinary incoming webhooks.
        var query = (url.queryItems ?? []).filter { !["with_components", "wait"].contains($0.name) }
        query.append(URLQueryItem(name: "with_components", value: "true"))
        query.append(URLQueryItem(name: "wait", value: "true"))
        url.queryItems = query
        guard let endpoint = url.string else { return }
        // Snapshot the message and application client so the task does not retain request or model state.
        let message = payload(collection, submitter: submitter, resubmitted: resubmitted)
        let collectionID = collection.id?.uuidString ?? "unknown"
        let client = req.application.client
        let logger = req.logger
        Task.detached {
            do {
                var request = ClientRequest(method: .POST, url: URI(string: endpoint), timeout: .seconds(5))
                try request.content.encode(message)
                let response = try await client.send(request)
                if !(200..<300).contains(response.status.code) {
                    logger.warning("Discord moderation notification failed", metadata: [
                        "collection_id": .string(collectionID),
                        "status": .string(String(response.status.code))
                    ])
                }
            } catch {
                // Transport errors may contain the secret webhook URL. Do not log their text.
                logger.warning("Discord moderation notification could not be delivered", metadata: [
                    "collection_id": .string(collectionID)
                ])
            }
        }
    }

    /// Builds a moderation message with previews and a link to its collection in the queue.
    ///
    /// - Parameters:
    ///   - collection: The collection's public details and preview images.
    ///   - submitter: The profile whose display name appears in the message.
    ///   - resubmitted: Whether to label the message as a resubmission.
    /// - Returns: A message with at most four preview images and automatic mentions disabled.
    static func payload(_ collection: WallpaperCollectionDTOV1, submitter: User, resubmitted: Bool) -> Payload {
        let moderationURL = collection.id.map {
            dashboardURL + "#collection-" + $0.uuidString.lowercased()
        } ?? dashboardURL
        let action = resubmitted ? "Resubmitted" : "Submitted"
        let count = collection.wallpapers?.count ?? 0
        let noun = count == 1 ? "wallpaper" : "wallpapers"
        let content = "## " + limited(collection.name, to: 256) + "\n"
            + action + " for review by **" + limited(submitter.name, to: 256)
            + "** · \(count) \(noun)"
        let previews = (collection.wallpapers ?? []).compactMap { wallpaper in
            [wallpaper.proxyImageURL, wallpaper.imageURL].compactMap { $0 }.first { url in
                ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
            }
        }.prefix(4)
        // A shared embed URL lets Discord group the images into one compact gallery.
        let embeds = previews.map { url in
            Embed(url: moderationURL, image: EmbedImage(url: url.absoluteString))
        }
        return Payload(
            content: content,
            embeds: embeds,
            components: [ActionRow(components: [LinkButton(label: "Review collection", url: moderationURL)])]
        )
    }

    /// Bound UTF-16 length conservatively, keeping the summary within Discord's content limit.
    private static func limited(_ value: String, to limit: Int) -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "None" }
        var result = ""
        var length = 0
        for scalar in text.unicodeScalars {
            let width = scalar.value > 0xFFFF ? 2 : 1
            guard length + width <= limit else { break }
            result.unicodeScalars.append(scalar)
            length += width
        }
        return result
    }

    struct Payload: Content {
        let content: String
        let embeds: [Embed]
        let components: [ActionRow]
        var allowedMentions = AllowedMentions()

        enum CodingKeys: String, CodingKey {
            case content, embeds, components
            case allowedMentions = "allowed_mentions"
        }
    }

    struct AllowedMentions: Content {
        var parse: [String] = []
    }

    struct Embed: Content {
        let url: String
        let image: EmbedImage
    }

    struct EmbedImage: Content {
        let url: String
    }

    struct ActionRow: Content {
        var type = 1
        let components: [LinkButton]
    }

    struct LinkButton: Content {
        var type = 2
        var style = 5
        let label: String
        let url: String
    }
}

extension Application {
    private struct DiscordModerationWebhookKey: StorageKey {
        typealias Value = String
    }

    var discordModerationWebhookURL: String? {
        get { storage[DiscordModerationWebhookKey.self] }
        set { storage[DiscordModerationWebhookKey.self] = newValue }
    }
}
