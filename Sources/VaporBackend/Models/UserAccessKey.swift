import Fluent
import Vapor

extension User {
    /// A named API key stored as a hash and display prefix for one profile.
    final class AccessKey: Model, Authenticatable, @unchecked Sendable {
        static let schema = "user_access_keys"

        @ID(custom: .id)
        var id: String?

        @Field(key: "name")
        var name: String

        @Field(key: "display_prefix")
        var displayPrefix: String

        @Field(key: "key_hash")
        var keyHash: String

        @Parent(key: "user_id")
        var user: User

        init() {}

        /// Creates an unsaved key record from a secret supplied by the caller.
        ///
        /// - Parameters:
        ///   - id: The key record's UUID, generated when omitted.
        ///   - name: The display name of the key.
        ///   - key: The complete raw secret to hash, which is not retained on the record.
        /// - Throws: An encoding error if the key cannot be hashed.
        /// - Important: Assign the owning user's ID and save the record separately.
        init(id: UUID = UUID(), name: String, key: String) throws {
            self.id = id.uuidString
            self.keyHash = try Self.generateHash(from: key)
            self.displayPrefix = String(key.prefix(12))
            self.name = name
        }

        /// Builds a key-list response without exposing the raw secret.
        ///
        /// - Returns: The key's ID, display name, and prefix, with `key` omitted.
        /// - Throws: A missing-ID error if the key has no record ID.
        func toDTO() throws -> APIKeyDTOV1 {
            try .init(id: requireID(), name: name, key: nil, displayPrefix: displayPrefix)
        }

        /// Computes the lookup hash for a raw API key.
        ///
        /// - Parameter key: The complete raw key, including its `sk_` prefix when present.
        /// - Returns: The SHA-256 hash as lowercase hexadecimal text.
        /// - Throws: An encoding error if the key cannot be represented as UTF-8.
        static func generateHash(from key: String) throws -> String {
            guard let data = key.data(using: .utf8) else {
                throw CryptoError.unwrapFailure
            }

            let hashed = SHA256.hash(data: data)

            return hashed.compactMap { byte in
                String(format: "%02hhx", byte)
            }.joined()
        }
    }
}
