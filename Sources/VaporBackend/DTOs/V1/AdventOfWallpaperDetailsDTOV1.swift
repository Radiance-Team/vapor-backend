import Vapor

/// A collection’s positive Advent year and day.
struct AdventOfWallpaperDetailsDTOV1: Content, Equatable {
    let year: Int
    let day: Int

    /// Creates Advent metadata from a year and day.
    ///
    /// - Returns: The supplied positive year and day.
    /// - Throws: HTTP 400 if either number is zero or negative.
    func toModel() throws -> AdventOfWallpaperDetails {
        guard year > 0, day > 0 else {
            throw Abort(.badRequest, reason: "Advent year and day must be positive integers")
        }
        return .init(year: year, day: day)
    }
}
