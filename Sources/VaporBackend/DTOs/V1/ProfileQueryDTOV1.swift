import Fluent
import Vapor

/// Query fields for the retained legacy profile-registration route.
struct ProfileCreateQueryV1: Content, SocialLinkInput {
    let name: String?
    let color: String?
    let order: Int?
    let primaryRole: Role?
    let roles: String?
    let longDescription: String?
    let shortDescription: String?
    
    let facebook: String?
    let twitter: String?
    let linkedin: String?
    let instagram: String?
    let bluesky: String?
    let github: String?
    let mastodon: String?
    let website: String?
    let youtube: String?
    let kofi: String?
    let patreon: String?
    let buymeacoffee: String?
    let paypal: String?
    let venmo: String?
    let cashapp: String?
    
    /// Recognized roles from the comma-separated `roles` field, in input order.
    ///
    /// Ignores unknown values and returns an empty list if the field is omitted.
    var parsedRoles: [Role] {
        roles?.components(separatedBy: ",").compactMap { Role(rawValue: $0.trimmingCharacters(in: .whitespaces)) } ?? []
    }
    
    /// Social and tip links supplied at registration, with empty strings treated as absent.
    var parsedSocials: Socials {
        Socials(
            facebook: facebook?.isEmpty == false ? facebook : nil,
            twitter: twitter?.isEmpty == false ? twitter : nil,
            linkedin: linkedin?.isEmpty == false ? linkedin : nil,
            instagram: instagram?.isEmpty == false ? instagram : nil,
            bluesky: bluesky?.isEmpty == false ? bluesky : nil,
            github: github?.isEmpty == false ? github : nil,
            mastodon: mastodon?.isEmpty == false ? mastodon : nil,
            website: website?.isEmpty == false ? website : nil,
            youtube: youtube?.isEmpty == false ? youtube : nil,
            kofi: kofi?.isEmpty == false ? kofi : nil,
            patreon: patreon?.isEmpty == false ? patreon : nil,
            buymeacoffee: buymeacoffee?.isEmpty == false ? buymeacoffee : nil,
            paypal: paypal?.isEmpty == false ? paypal : nil,
            venmo: venmo?.isEmpty == false ? venmo : nil,
            cashapp: cashapp?.isEmpty == false ? cashapp : nil
        )
    }
}

/// Optional self-service profile edits, with team-role fields rejected by the handler.
struct ProfileUpdateQueryV1: Content, SocialLinkInput {
    let name: String?
    let color: String?
    let order: Int?
    let primaryRole: Role?
    let roles: String?
    let longDescription: String?
    let shortDescription: String?
    let replaceImage: Bool?
    
    let facebook: String?
    let twitter: String?
    let linkedin: String?
    let instagram: String?
    let bluesky: String?
    let github: String?
    let mastodon: String?
    let website: String?
    let youtube: String?
    let kofi: String?
    let patreon: String?
    let buymeacoffee: String?
    let paypal: String?
    let venmo: String?
    let cashapp: String?
    
    /// Applies only social and tip links supplied in a profile update.
    ///
    /// - Parameter socials: The existing saved profile links to update in place.
    /// - Note: Omitting a field keeps its current link, while passing an empty string clears it.
    ///   This does not save the profile.
    func updateSocials(_ socials: Socials) {
        let updates: [(String?, ReferenceWritableKeyPath<Socials, String?>)] = [
            (facebook, \.facebook), (twitter, \.twitter), (linkedin, \.linkedin),
            (instagram, \.instagram), (bluesky, \.bluesky), (github, \.github),
            (mastodon, \.mastodon), (website, \.website), (youtube, \.youtube),
            (kofi, \.kofi), (patreon, \.patreon), (buymeacoffee, \.buymeacoffee),
            (paypal, \.paypal), (venmo, \.venmo), (cashapp, \.cashapp)
        ]
        for (value, field) in updates {
            if let value { socials[keyPath: field] = value.isEmpty ? nil : value }
        }
    }
}
