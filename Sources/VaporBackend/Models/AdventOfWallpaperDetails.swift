import Fluent

/// Advent of Wallpapers metadata for a collection, matching Radiance-iOS.
final class AdventOfWallpaperDetails: Fields, @unchecked Sendable {
    @OptionalField(key: "year")
    var year: Int?

    @OptionalField(key: "day")
    var day: Int?

    init() {}

    init(year: Int, day: Int) {
        self.year = year
        self.day = day
    }

    func toDTO() -> AdventOfWallpaperDetailsDTOV1? {
        guard let year, let day else { return nil }
        return .init(year: year, day: day)
    }
}
