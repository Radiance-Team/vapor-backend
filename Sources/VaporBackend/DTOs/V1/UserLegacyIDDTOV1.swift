import Vapor

struct UserLegacyIDRequestDTOV1: Content {
    let legacyID: String
}

struct UserLegacyIDResponseDTOV1: Content {
    let id: UUID
    let legacyID: String?
}
