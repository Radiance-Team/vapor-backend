import Foundation

/// Administrative permissions are unrelated to public team titles.
enum AccessRole: String, Codable, Sendable {
    case member, moderator, admin
}
