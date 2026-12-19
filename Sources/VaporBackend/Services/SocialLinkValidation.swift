import Foundation
import Vapor

/// Platform host rules shared by profile creation and updates.
enum SocialLinkPlatform: String, CaseIterable {
    case facebook, twitter, linkedin, instagram, bluesky, github, mastodon, website, youtube
    case kofi, patreon, buymeacoffee, paypal, venmo, cashapp

    /// Only these exact hosts and their `www.` variants are accepted.
    /// Platform redirect/shortener domains must not be added as aliases.
    /// Website and Mastodon can use independent domains.
    var hosts: [String]? {
        switch self {
        case .facebook: ["facebook.com"]
        case .twitter: ["twitter.com", "x.com"]
        case .linkedin: ["linkedin.com"]
        case .instagram: ["instagram.com"]
        case .bluesky: ["bsky.app"]
        case .github: ["github.com"]
        case .youtube: ["youtube.com"]
        case .kofi: ["ko-fi.com"]
        case .patreon: ["patreon.com"]
        case .buymeacoffee: ["buymeacoffee.com"]
        case .paypal: ["paypal.com", "paypal.me"]
        case .venmo: ["venmo.com"]
        case .cashapp: ["cash.app"]
        case .mastodon, .website: nil
        }
    }

    /// Requires an absolute web URL without credentials or browser-repaired input.
    /// Empty and omitted values retain their existing clear/preserve semantics.
    func validate(_ value: String?) throws {
        guard let value, !value.isEmpty else { return }
        let expected = hosts.map { " on " + $0.joined(separator: " or ") } ?? ""
        let error = Abort(.badRequest, reason: "\(rawValue) must be a valid http:// or https:// URL\(expected)")
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !value.contains("\\"),
              let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              value.lowercased().hasPrefix(scheme + "://"),
              components.user == nil, components.password == nil,
              let host = components.url?.host?.lowercased(), !host.isEmpty,
              components.port.map({ $0 == (scheme == "https" ? 443 : 80) }) ?? true else {
            throw error
        }
        // Reject encoded host names and Unicode lookalikes before hostname comparison.
        guard let authority = value.components(separatedBy: "://").dropFirst().first?
            .prefix(while: { !"/?#".contains($0) }),
              !authority.contains("%"),
              hosts == nil || authority.unicodeScalars.allSatisfy({ $0.isASCII }) else { throw error }
        if let hosts, !hosts.contains(where: { host == $0 || host == "www." + $0 }) { throw error }
    }
}

/// All writable profile shapes expose the same optional link fields.
protocol SocialLinkInput {
    var facebook: String? { get }
    var twitter: String? { get }
    var linkedin: String? { get }
    var instagram: String? { get }
    var bluesky: String? { get }
    var github: String? { get }
    var mastodon: String? { get }
    var website: String? { get }
    var youtube: String? { get }
    var kofi: String? { get }
    var patreon: String? { get }
    var buymeacoffee: String? { get }
    var paypal: String? { get }
    var venmo: String? { get }
    var cashapp: String? { get }
}

extension SocialLinkInput {
    /// Validates only supplied links, so unrelated edits can retain legacy values.
    func validateSocialLinks() throws {
        let links: [(SocialLinkPlatform, String?)] = [
            (.facebook, facebook), (.twitter, twitter), (.linkedin, linkedin),
            (.instagram, instagram), (.bluesky, bluesky), (.github, github),
            (.mastodon, mastodon), (.website, website), (.youtube, youtube),
            (.kofi, kofi), (.patreon, patreon), (.buymeacoffee, buymeacoffee),
            (.paypal, paypal), (.venmo, venmo), (.cashapp, cashapp)
        ]
        for (platform, value) in links { try platform.validate(value) }
    }
}
