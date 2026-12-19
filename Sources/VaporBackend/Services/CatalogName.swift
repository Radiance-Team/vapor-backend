import Foundation
import Vapor

/// Validates collection and wallpaper names without changing their formatting.
enum CatalogName {
    /// Returns the supplied name or throws HTTP 400 if it is missing or contains only whitespace.
    static func validate(_ name: String?) throws -> String {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Abort(.badRequest, reason: "Name is required")
        }
        return name
    }
}
