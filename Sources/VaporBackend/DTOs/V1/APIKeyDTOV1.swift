import Fluent
import Vapor

/// An API key response that includes the raw secret only when the key is created.
struct APIKeyDTOV1: Content {
    let id: String?
    let name: String?
    var key: String?
    let displayPrefix: String?
}

/// The display name supplied when creating an API key.
struct APIKeyCreateRequestDTOV1: Content {
    let name: String?
}
