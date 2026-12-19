@testable import VaporBackend
import Fluent
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Administrator artist verification", .serialized)
struct V1AdminArtistVerificationTests {
    private let fixture = ImportedUserFixture()

    @Test("Administrators can set and clear public artist verification")
    func setAndClearVerification() async throws {
        try await fixture.withApp { app in
            let artist = try await fixture.imported(app)
            let artistID = try artist.requireID()
            let (_, adminKey) = try await fixture.admin(app)
            #expect(!artist.isVerifiedArtist)

            try await setVerification(true, userID: artistID, token: adminKey, on: app)
            #expect(try await User.find(artistID, on: app.db)?.isVerifiedArtist == true)
            try await app.testing().test(.GET, "v1/users/\(artistID)") { response async throws in
                #expect(response.status == .ok)
                #expect(try response.content.decode(UserDTOV1.self).isVerifiedArtist)
            }

            try await setVerification(false, userID: artistID, token: adminKey, on: app)
            #expect(try await User.find(artistID, on: app.db)?.isVerifiedArtist == false)
            #expect(try await ReplicationOutbox.query(on: app.db).filter(\.$kind == .user).count() == 2)
        }
    }

    @Test("Verification changes require an administrator and an existing user")
    func authorizationAndMissingUser() async throws {
        try await fixture.withApp { app in
            let artist = try await fixture.imported(app)
            let artistID = try artist.requireID()
            let member = try await fixture.imported(app, clerkID: "member_subject")
            let memberKey = try await fixture.key(for: member, on: app)
            let (_, adminKey) = try await fixture.admin(app)

            try await app.testing().test(.PUT, "v1/admin/users/\(artistID)/verified", beforeRequest: {
                try $0.content.encode(UserVerifiedArtistRequestDTOV1(isVerifiedArtist: true))
            }, afterResponse: { response in
                #expect(response.status == .unauthorized)
            })
            try await app.testing().test(.PUT, "v1/admin/users/\(artistID)/verified", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: memberKey)
                try $0.content.encode(UserVerifiedArtistRequestDTOV1(isVerifiedArtist: true))
            }, afterResponse: { response in
                #expect(response.status == .forbidden)
            })
            try await app.testing().test(.PUT, "v1/admin/users/\(UUID())/verified", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: adminKey)
                try $0.content.encode(UserVerifiedArtistRequestDTOV1(isVerifiedArtist: true))
            }, afterResponse: { response in
                #expect(response.status == .notFound)
            })
            #expect(try await User.find(artistID, on: app.db)?.isVerifiedArtist == false)
        }
    }

    private func setVerification(
        _ isVerifiedArtist: Bool,
        userID: UUID,
        token: String,
        on app: Application
    ) async throws {
        try await app.testing().test(.PUT, "v1/admin/users/\(userID)/verified", beforeRequest: {
            $0.headers.bearerAuthorization = .init(token: token)
            try $0.content.encode(UserVerifiedArtistRequestDTOV1(isVerifiedArtist: isVerifiedArtist))
        }, afterResponse: { response async throws in
            #expect(response.status == .ok)
            let user = try response.content.decode(UserDTOV1.self)
            #expect(user.id == userID)
            #expect(user.isVerifiedArtist == isVerifiedArtist)
        })
    }
}
