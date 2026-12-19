import Fluent
import Foundation

final class Socials: Fields, @unchecked Sendable {
    
    @OptionalField(key: "facebook")
    var facebook: String?
    
    @OptionalField(key: "twitter")
    var twitter: String?
    
    @OptionalField(key: "linkedin")
    var linkedin: String?
    
    @OptionalField(key: "instagram")
    var instagram: String?
    
    @OptionalField(key: "bluesky")
    var bluesky: String?
    
    @OptionalField(key: "github")
    var github: String?
    
    @OptionalField(key: "mastodon")
    var mastodon: String?
    
    @OptionalField(key: "website")
    var website: String?
    
    @OptionalField(key: "youtube")
    var youtube: String?

    @OptionalField(key: "kofi")
    var kofi: String?

    @OptionalField(key: "patreon")
    var patreon: String?

    @OptionalField(key: "buymeacoffee")
    var buymeacoffee: String?

    @OptionalField(key: "paypal")
    var paypal: String?

    @OptionalField(key: "venmo")
    var venmo: String?

    @OptionalField(key: "cashapp")
    var cashapp: String?

    init() { }
    
    init(
        facebook: String? = nil,
        twitter: String? = nil,
        linkedin: String? = nil,
        instagram: String? = nil,
        bluesky: String? = nil,
        github: String? = nil,
        mastodon: String? = nil,
        website: String? = nil,
        youtube: String? = nil,
        kofi: String? = nil,
        patreon: String? = nil,
        buymeacoffee: String? = nil,
        paypal: String? = nil,
        venmo: String? = nil,
        cashapp: String? = nil
    ) {
        self.facebook = facebook
        self.twitter = twitter
        self.linkedin = linkedin
        self.instagram = instagram
        self.bluesky = bluesky
        self.github = github
        self.mastodon = mastodon
        self.website = website
        self.youtube = youtube
        self.kofi = kofi
        self.patreon = patreon
        self.buymeacoffee = buymeacoffee
        self.paypal = paypal
        self.venmo = venmo
        self.cashapp = cashapp
    }
    
    func toDTO() -> SocialsDTOV1 {
        return .init(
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
}
