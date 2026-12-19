@testable import VaporBackend
import Fluent
import JWTKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Profile names", .serialized)
struct V1ProfileNameTests {
    @Test("Reserved names match the whole name across case, spacing, and character widths")
    func reservedNames() throws {
        for name in ["Artist", " \tArTiSt\n", "ＡＲＴＩＳＴ", "Radiance   Support", "Administrator"] {
            #expect(throws: Abort.self) { try ProfileName.validate(name) }
        }
        try ProfileName.validate("New Artist")
    }

    @Test("Profile names block profanity, slurs, and common disguised spellings without blocking ordinary words")
    func blockedLanguage() throws {
        for name in ["Studio Shit", "Faggot", "Alligator—Bait", "FÚＣＫ", "artist f.u.c.k", "f u c k", "sh1t", "fu\u{200B}ck", "🖕🏽",
                     "fuuuuck", "phuck", "fvck", "f*ck", "sh!t", "whores", "ShitArt", "SHITArt", "xXfuckXx"] {
            #expect(throws: Abort.self) { try ProfileName.validate(name) }
        }
        for name in ["Cassidy Dickson", "Scunthorpe Studio", "Ho Lin", "Fu Dong", "Studio 54",
                     "Matsushita", "Essex Lights", "Spices", "Phoenix", "Star*Light", "Mississippi", "DeShawn",
                     "Phuc Nguyen", "Snigger Studio", "Assess Design", "VanDyke", "J*P"] {
            try ProfileName.validate(name)
        }
    }

    @Test("Profile writes reject disallowed names and let users rename a backend-assigned profile")
    func profileWrites() async throws {
        let fixture = ImportedUserFixture()
        let signer = try await TestClerkSigner.make()
        let claims = ClerkClaims(sub: "artist_subject", iss: "https://issuer.example.test", exp: .init(value: .now.addingTimeInterval(600)))
        let token = try await signer.keys.sign(claims, kid: "test")
        try await fixture.withApp(respond: { request in
            if request.url.host == "issuer.example.test" {
                return .init(headers: ["Content-Type": "application/json"], body: ByteBuffer(bytes: signer.jwks))
            }
            #expect(request.url.host == "api.clerk.com")
            var response = ClientResponse()
            try response.content.encode(["id": "artist_subject", "first_name": "Shit"])
            return response
        }) { app in
            try await app.testing().test(.GET, "v1/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: token)
            }, afterResponse: { response async throws in #expect(response.status == .ok) })
            let member = try #require(try await User.query(on: app.db).filter(\.$clerkID == "artist_subject").first())
            #expect(member.name == "Artist")

            for (query, errorReason, expectedName): (String, String?, String) in [
                ("color=blue", nil, "Artist"),
                ("name=%20aRtIsT%20&replaceImage=true", "reserved", "Artist"),
                ("name=Sh1t%20Studio&replaceImage=true", "inappropriate language", "Artist"),
                ("name=New%20Artist", nil, "New Artist")
            ] {
                try await app.testing().test(.PUT, "v1/me?" + query, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                }, afterResponse: { response async throws in
                    #expect(response.status == (errorReason == nil ? .ok : .badRequest))
                    if let errorReason { #expect(response.body.string.contains(errorReason)) }
                })
                #expect(try await User.find(member.id, on: app.db)?.name == expectedName)
            }

            let (_, adminKey) = try await fixture.admin(app)
            try await app.testing().test(.POST, "v1/admin/users", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminKey)
                try $0.content.encode(["name": "Artist"])
            }, afterResponse: { response async throws in
                #expect(response.status == .badRequest)
                #expect(response.body.string.contains("reserved"))
            })
            #expect(try await User.query(on: app.db).count() == 2)
        }
    }
}
