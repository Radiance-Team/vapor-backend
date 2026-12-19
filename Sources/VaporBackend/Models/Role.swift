import Foundation

enum Role: String, Codable, CaseIterable, Sendable {
    case founder, developer, designer, artist, tester, marketing
    case ambassador = "ambasador"
    case partner
    case qualityAssurance = "quality assurance"
    case communityManager = "community manager"
}
