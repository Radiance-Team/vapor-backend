import Foundation

/// A Firestore document containing only fields managed by backend replication.
///
/// `name` is relative to the database document prefix until the transport builds a write.
struct MirrorDocument: Codable, Sendable, Equatable {
    let name: String
    let fields: [String: MirrorValue]
}

/// The subset of Firestore REST value types used by the legacy catalog projection.
///
/// - Important: Populate only one value representation. Firestore integers are encoded as decimal strings.
struct MirrorValue: Codable, Sendable, Equatable {
    var nullValue: String?
    var stringValue: String?
    var booleanValue: Bool?
    var integerValue: String?
    var doubleValue: Double?
    var timestampValue: String?
    var arrayValue: MirrorArray?
    var mapValue: MirrorMap?
    /// Clears a managed optional value without replacing unknown sibling fields.
    static let null = Self(nullValue: "NULL_VALUE")
    /// Encodes a string field in Firestore REST format.
    static func string(_ value: String) -> Self { .init(stringValue: value) }
    /// Encodes a Boolean field in Firestore REST format.
    static func boolean(_ value: Bool) -> Self { .init(booleanValue: value) }
    /// Encodes an integer using Firestore’s decimal-string representation.
    static func integer(_ value: Int) -> Self { .init(integerValue: String(value)) }
    /// Encodes an array of strings, including an explicitly empty array.
    static func strings(_ value: [String]) -> Self { .init(arrayValue: .init(values: value.map(Self.string))) }
    /// Encodes a date as an ISO 8601 timestamp with fractional seconds.
    static func timestamp(_ value: Date) -> Self {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return .init(timestampValue: formatter.string(from: value))
    }
}
/// The Firestore REST envelope for array elements.
struct MirrorArray: Codable, Sendable, Equatable {
    let values: [MirrorValue]

    init(values: [MirrorValue]) { self.values = values }

    /// Firestore omits the repeated values field for an empty array.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        values = try container.decodeIfPresent([MirrorValue].self, forKey: .values) ?? []
    }

    private enum CodingKeys: String, CodingKey { case values }
}
/// The Firestore REST envelope for named fields in a nested map.
struct MirrorMap: Codable, Sendable, Equatable {
    let fields: [String: MirrorValue]

    init(fields: [String: MirrorValue]) { self.fields = fields }

    /// Firestore omits the fields map for an empty map value.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fields = try container.decodeIfPresent([String: MirrorValue].self, forKey: .fields) ?? [:]
    }

    private enum CodingKeys: String, CodingKey { case fields }
}
