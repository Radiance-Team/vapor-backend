import Fluent

final class WallpaperCollectionSize: Fields, @unchecked Sendable {
    @OptionalField(key: "width")
    var width: Double?

    @OptionalField(key: "height")
    var height: Double?

    init() {}

    init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    func toDTO() -> WallpaperCollectionSizeDTOV1? {
        guard let width, let height else { return nil }
        return .init(width: width, height: height)
    }
}
