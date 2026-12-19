@testable import VaporBackend
import Foundation
import Testing
import Vapor

@Suite("Social platform URL validation")
struct SocialLinkValidationTests {
    @Test("All platforms accept their documented hosts and www variants")
    func allowedHosts() throws {
        let hosts: [(SocialLinkPlatform, [String])] = [
            (.facebook, ["facebook.com"]), (.twitter, ["twitter.com", "x.com"]),
            (.linkedin, ["linkedin.com"]), (.instagram, ["instagram.com"]),
            (.bluesky, ["bsky.app"]), (.github, ["github.com"]),
            (.youtube, ["youtube.com"]), (.kofi, ["ko-fi.com"]),
            (.patreon, ["patreon.com"]), (.buymeacoffee, ["buymeacoffee.com"]),
            (.paypal, ["paypal.com", "paypal.me"]), (.venmo, ["venmo.com"]), (.cashapp, ["cash.app"])
        ]
        for (platform, domains) in hosts {
            for domain in domains {
                try platform.validate("https://\(domain)/artist?ref=profile#about")
                try platform.validate("HTTP://WWW.\(domain.uppercased())/artist")
                try platform.validate("https://\(domain):443/artist")
            }
        }
        try SocialLinkPlatform.mastodon.validate("https://mastodon.social/@artist")
        try SocialLinkPlatform.mastodon.validate("https://independent.example/@artist")
        try SocialLinkPlatform.website.validate("https://artist.example/portfolio")
        try SocialLinkPlatform.website.validate("http://artist.example:80/portfolio")
        try SocialLinkPlatform.website.validate("https://bücher.example/portfolio")
        try SocialLinkPlatform.mastodon.validate("https://bücher.example/@artist")
        try SocialLinkPlatform.website.validate("http://[::1]/portfolio")
    }

    @Test("Named platforms reject shorteners and redirect domains, including www variants")
    func platformShorteners() throws {
        let redirectHosts = ["t.co", "youtu.be", "fb.me", "fb.watch", "lnkd.in", "git.io", "l.instagram.com", "l.facebook.com"]
        for platform in SocialLinkPlatform.allCases where platform.hosts != nil {
            for host in redirectHosts {
                for authority in [host, "www." + host, host.uppercased()] {
                    #expect(throws: Abort.self) { try platform.validate("https://\(authority)/short-link") }
                }
            }
        }
        try SocialLinkPlatform.youtube.validate("https://youtube.com/@artist")
        try SocialLinkPlatform.youtube.validate("https://www.youtube.com/@artist")
    }

    @Test("Platform hosts cannot be supplied as a path, suffix, userinfo or lookalike")
    func deceptiveHosts() {
        for platform in SocialLinkPlatform.allCases where platform.hosts != nil {
            for host in platform.hosts ?? [] {
                for value in [
                    "https://\(host).evil.example/artist", "https://evil-\(host)/artist",
                    "https://evil.example/\(host)", "https://evil.example?next=https://\(host)",
                    "https://\(host)@evil.example/artist", "https://evil.example@\(host)/artist",
                    "https://user:secret@\(host)/artist", "https://\(host)./artist",
                    "https://mobile.\(host)/artist", "https://\(host.replacingOccurrences(of: ".", with: "%2E"))/artist"
                ] {
                    #expect(throws: Abort.self) { try platform.validate(value) }
                }
            }
            #expect(throws: Abort.self) { try platform.validate("https://unrelated.example/artist") }
        }
        #expect(throws: Abort.self) { try SocialLinkPlatform.twitter.validate("https://х.com/artist") }
        #expect(throws: Abort.self) { try SocialLinkPlatform.instagram.validate("https://ｉｎｓｔａｇｒａｍ.com/artist") }
        #expect(throws: Abort.self) { try SocialLinkPlatform.instagram.validate("https://instagram。com/artist") }
    }

    @Test("Every field rejects non-web and malformed URLs but permits clearing")
    func invalidURLs() throws {
        for platform in SocialLinkPlatform.allCases {
            try platform.validate(nil)
            try platform.validate("")
            let host = platform.hosts?.first ?? "artist.example"
            for value in [
                "artist", "\(host)/artist", "//\(host)/artist", "https:/\(host)/artist",
                "ftp://\(host)/artist", "javascript:alert(1)", "mailto:artist@\(host)",
                "https://", "https:///\(host)", "https://\(host):abc/artist", "https://\(host):99999/artist",
                "https://\(host):0/artist", "https://\(host):8080/artist", "http://\(host):443/artist",
                " https://\(host)/artist", "https://\(host)/artist ",
                "https://\(host)/a b", "https://\(host)\n/artist", "https://\(host)\\@evil.example/artist",
                "https://user@\(host)/artist"
            ] {
                #expect(throws: Abort.self) { try platform.validate(value) }
            }
        }
    }

    @Test("Legacy registration validates the same platform contract")
    func registration() throws {
        let decoder = JSONDecoder()
        let accepted = try decoder.decode(ProfileCreateQueryV1.self, from: Data(#"{"twitter":"https://x.com/artist"}"#.utf8))
        try accepted.validateSocialLinks()
        let rejected = try decoder.decode(ProfileCreateQueryV1.self, from: Data(#"{"instagram":"https://x.com/artist"}"#.utf8))
        #expect(throws: Abort.self) { try rejected.validateSocialLinks() }
    }
}
