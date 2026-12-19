@testable import VaporBackend
import Fluent
import JWTKit
import Testing
import Vapor
import VaporTesting

@Suite("API v1: Administrator impersonation", .serialized)
struct V1AdminImpersonationTests {
    @Test("Clerk and API-key administrators act as the selected user without losing the real actor")
    func existingActions() async throws {
        try await withBackendApp { app in
            let admin = User(clerkID: "user_admin", name: "Administrator", imageURL: URL(string: "https://example.com/admin.png")!, color: "blue")
            admin.accessRole = .admin
            let member = User(clerkID: "user_member", name: "Member", imageURL: URL(string: "https://example.com/member.png")!, color: "blue")
            let imported = User(name: "Imported artist", imageURL: URL(string: "https://example.com/artist.png")!, color: "blue")
            for (user, token) in [(admin, "sk_admin"), (member, "sk_member")] {
                user.isTeamMember = true
                try await user.create(on: app.db)
                let key = try User.AccessKey(name: "Test", key: token)
                key.$user.id = try user.requireID()
                try await key.create(on: app.db)
            }
            try await imported.create(on: app.db)
            let signer = try await TestClerkSigner.make()
            app.clients.use { app in
                TestHTTPClient(eventLoop: app.eventLoopGroup.next()) { _ in
                    ClientResponse(headers: ["Content-Type": "application/json"], body: ByteBuffer(bytes: signer.jwks))
                }
            }
            let clerkToken = try await signer.keys.sign(ClerkClaims(sub: "user_admin",
                iss: Environment.get("CLERK_ISSUER") ?? "https://clerk.radiancewallpapers.com",
                exp: .init(value: .now.addingTimeInterval(600))), kid: "test")
            let memberClerkToken = try await signer.keys.sign(ClerkClaims(sub: "user_member",
                iss: Environment.get("CLERK_ISSUER") ?? "https://clerk.radiancewallpapers.com",
                exp: .init(value: .now.addingTimeInterval(600))), kid: "test")
            for token in ["sk_admin", clerkToken] {
                let importedPath = "v1/admin/by-id/\(try imported.requireID())"
                try await app.testing().test(.GET, "\(importedPath)/me", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(UserDTOV1.self).id == imported.id)
                })
                try await app.testing().test(.PUT, "\(importedPath)/me?name=Community%20artist", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                }, afterResponse: { #expect($0.status == .ok) })
                try await app.testing().test(.POST, "\(importedPath)/collections", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    $0.headers.contentType = .json
                    $0.body = ByteBuffer(string: """
                    {"name":"Community submission","isExclusive":false,"artists":[],"wallpapers":[]}
                    """)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(WallpaperCollectionDTOV1.self).ownerID == imported.id)
                })
                try await app.testing().test(.PUT, "v1/admin/user_member/me?name=Acting%20Member", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    #expect(try response.content.decode(UserDTOV1.self).id == member.id)
                    #expect(try await ClerkProfileUpdate.query(on: app.db).count() == 0)
                })
                let collection = WallpaperCollection(lastUpdateDate: .now, name: "Recovered", isExclusive: false, aiUse: "none", tags: [])
                try await collection.create(on: app.db)
                try await app.testing().test(.POST, "v1/admin/user_member/admin/ownership/collection/\(collection.requireID())", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    try $0.content.encode(OwnershipRecoveryRequestDTOV1(ownerID: member.requireID(), reason: "Verified owner"))
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let assignment = try response.content.decode(OwnershipAssignmentDTOV1.self)
                    #expect(assignment.ownerID == member.id)
                    #expect(assignment.actorID == admin.id)
                })
                try await app.testing().test(.POST, "v1/admin/user_member/me/collaborations", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    try $0.content.encode(CollaborationInvitationDTOV1(inviteeID: admin.requireID(), collectionID: collection.requireID(), permissions: [.edit]))
                }, afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let grant = try response.content.decode(CollaborationGrantDTOV1.self)
                    #expect(grant.ownerID == member.id)
                    #expect(grant.inviteeID == admin.id)
                })
                // Reach preview validation without starting an external rendering job.
                try await app.testing().test(.POST, "v1/admin/user_member/generate-og", beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: token)
                    try $0.content.encode(GenerateOGRequestV1(collectionId: "", wallpaperIds: [], formats: nil))
                }, afterResponse: { #expect($0.status == .badRequest) })
            }
            for path in ["v1/admin/user_admin/me/collaborations", "v1/admin/user_admin/admin/ownership/collection/\(UUID())", "v1/admin/user_admin/generate-og"] {
                try await app.testing().test(.POST, path, beforeRequest: {
                    $0.headers.bearerAuthorization = .init(token: "sk_member")
                }, afterResponse: { #expect($0.status == .forbidden) })
            }
            try await app.testing().test(.GET, "v1/admin/by-id/\(imported.requireID())/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_member")
            }, afterResponse: { #expect($0.status == .forbidden) })
            try await app.testing().test(.GET, "v1/admin/by-id/invalid/me", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_admin")
            }, afterResponse: { #expect($0.status == .badRequest) })
            try await app.testing().test(.POST, "v1/admin/user_admin/generate-og", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: memberClerkToken)
            }, afterResponse: { #expect($0.status == .forbidden) })
            try await app.testing().test(.POST, "v1/admin/user_member/generate-og") {
                #expect($0.status == .unauthorized)
            }
            #expect(try await User.find(admin.id, on: app.db)?.name == "Administrator")
            try await app.testing().test(.PUT, "v1/admin/user_admin/me?name=Forbidden", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_member")
            }, afterResponse: { #expect($0.status == .forbidden) })
            // The ordinary management target is a backend UUID and must not trigger impersonation.
            try await app.testing().test(.PUT, "v1/admin/users/\(member.requireID())/access", beforeRequest: {
                $0.headers.bearerAuthorization = .init(token: "sk_admin")
                try $0.content.encode(UserAccessRequestDTOV1(accessRole: .moderator))
            }, afterResponse: { #expect($0.status == .ok) })
            #expect(try await User.find(member.id, on: app.db)?.accessRole == .moderator)
        }
    }
}
