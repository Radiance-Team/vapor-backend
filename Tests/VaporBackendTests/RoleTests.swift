@testable import VaporBackend
import Foundation
import Testing

@Suite("Team role spelling compatibility")
struct RoleTests {
    @Test(arguments: ["ambasador"])
    func decodesAmbassador(_ value: String) throws {
        let data = try JSONEncoder().encode(value)
        let role = try JSONDecoder().decode(Role.self, from: data)
        #expect(role == .ambassador)
        let encoded = try JSONEncoder().encode(role)
        #expect(try JSONDecoder().decode(String.self, from: encoded) == "ambasador")
    }

    @Test
    func rejectsUnknownRoles() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Role.self, from: Data("\"unknown\"".utf8))
        }
    }
}
