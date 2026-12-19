@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Profile social links", .serialized)
struct V1ProfileSocialLinkTests {
    private let fixture = ImportedUserFixture()

    @Test("Profile updates reject wrong hosts for every restricted platform without changing metadata or calling providers")
    func invalidUpdates() async throws {
        try await fixture.withApp(respond: { _ in
            Issue.record("Invalid social links must not contact a provider")
            throw Abort(.badGateway)
        }) { app in
            let member = try await fixture.imported(app, clerkID: "artist_subject")
            let key = try await fixture.key(for: member, on: app)
            let originalName = member.name
            for platform in SocialLinkPlatform.allCases where platform.hosts != nil {
                try await app.testing().test(.PUT, "v1/me?name=Changed&\(platform.rawValue)=https://evil.example/artist&replaceImage=true", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: key)
                    $0.body = ByteBuffer(string: "invalid image; must never reach a provider")
                }, afterResponse: { response async throws in
                    #expect(response.status == .badRequest)
                    #expect(response.body.string.contains(platform.rawValue))
                })
                #expect(try await User.find(member.id, on: app.db)?.name == originalName)
            }
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            #expect(try await UploadAsset.query(on: app.db).count() == 0)
        }
    }

    @Test("Platform URLs persist while omitted legacy links survive and empty links clear")
    func validUpdates() async throws {
        try await fixture.withApp { app in
            let member = try await fixture.imported(app, clerkID: "artist_subject")
            let key = try await fixture.key(for: member, on: app)
            member.socials.github = "legacy-handle"
            try await member.save(on: app.db)
            let updates = [
                ("twitter=https://twitter.com/artist", "https://twitter.com/artist" as String?),
                ("twitter=https://x.com/artist&instagram=https://www.instagram.com/artist", "https://x.com/artist"),
                ("twitter=", nil)
            ]
            for (query, expected) in updates {
                try await app.testing().test(.PUT, "v1/me?" + query, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: key)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let profile = try response.content.decode(UserDTOV1.self)
                    #expect(profile.socials?.twitter == expected)
                    #expect(profile.socials?.github == "legacy-handle")
                })
                let saved = try #require(try await User.find(member.id, on: app.db))
                #expect(saved.socials.twitter == expected)
                #expect(saved.socials.github == "legacy-handle")
            }
            #expect(try await User.find(member.id, on: app.db)?.socials.instagram == "https://www.instagram.com/artist")
        }
    }

    @Test("New admin profiles validate nested social and tip entries before insertion")
    func adminCreation() async throws {
        try await fixture.withApp { app in
            let (_, token) = try await fixture.admin(app)
            for platform in SocialLinkPlatform.allCases where platform.hosts != nil {
                try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    $0.headers.contentType = .json
                    $0.body = ByteBuffer(string: """
                    {"name":"New artist","socials":{"\(platform.rawValue)":"https://evil.example/artist"}}
                    """)
                }, afterResponse: { response async throws in #expect(response.status == .badRequest) })
            }
            #expect(try await User.query(on: app.db).count() == 1)
            #expect(try await ReplicationOutbox.query(on: app.db).count() == 0)
            try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
                $0.headers.contentType = .json
                $0.body = ByteBuffer(string: #"{"name":"New artist","socials":{"twitter":"https://x.com/artist","instagram":"https://instagram.com/artist","paypal":"https://paypal.me/artist"}}"#)
            }, afterResponse: { response async throws in
                #expect(response.status == .created)
                let profile = try response.content.decode(UserDTOV1.self)
                #expect(profile.socials?.twitter == "https://x.com/artist")
                #expect(profile.socials?.instagram == "https://instagram.com/artist")
                #expect(profile.socials?.paypal == "https://paypal.me/artist")
            })
        }
    }
}
