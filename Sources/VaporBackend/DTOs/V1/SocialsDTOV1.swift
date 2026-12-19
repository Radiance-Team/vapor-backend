import Fluent
import Vapor

struct SocialsDTOV1: Codable, Sendable, SocialLinkInput {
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
    
    var socialsAreEmpty: Bool {
        return [
            facebook,
            twitter,
            linkedin,
            instagram,
            bluesky,
            github,
            mastodon,
            website,
            youtube
        ].compactMap { $0?.isEmpty == false ? $0 : nil }.isEmpty
    }

    var tipsAreEmpty: Bool {
        return [
            kofi,
            patreon,
            buymeacoffee,
            paypal,
            venmo,
            cashapp
        ].compactMap { $0?.isEmpty == false ? $0 : nil }.isEmpty
    }

    var isEmpty: Bool {
        socialsAreEmpty && tipsAreEmpty
    }
    
    func toFields() -> Socials {
        .init(
            facebook: facebook,
            twitter: twitter,
            linkedin: linkedin,
            instagram: instagram,
            bluesky: bluesky,
            github: github,
            mastodon: mastodon,
            website: website,
            youtube: youtube,
            kofi: kofi,
            patreon: patreon,
            buymeacoffee: buymeacoffee,
            paypal: paypal,
            venmo: venmo,
            cashapp: cashapp
        )
    }
}
