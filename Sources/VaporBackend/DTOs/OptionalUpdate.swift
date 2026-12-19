/// Preserves the difference between an omitted JSON field and an explicit null.
///
/// ## Overview
///
/// Use the projected ``isProvided`` value to decide whether a partial update should be applied.
///
/// | JSON field | `isProvided` | `wrappedValue` |
/// | --- | --- | --- |
/// | Omitted | `false` | `nil` |
/// | `null` | `true` | `nil` |
/// | A value | `true` | The decoded value |
///
/// - Important: Explicitly assigning the wrapped value marks it as provided, including assignment of `nil`.
@propertyWrapper
struct OptionalUpdate<Value: Codable & Sendable>: Codable, Sendable {
    var wrappedValue: Value? {
        didSet { isProvided = true }
    }
    private(set) var isProvided: Bool
    var projectedValue: Self { self }

    init(wrappedValue: Value?) {
        self.wrappedValue = wrappedValue
        self.isProvided = wrappedValue != nil
    }

    init(from decoder: any Decoder) throws {
        self.wrappedValue = try decoder.singleValueContainer().decode(Value?.self)
        self.isProvided = true
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode<Value>(_ type: OptionalUpdate<Value>.Type, forKey key: Key) throws -> OptionalUpdate<Value> {
        guard contains(key) else { return .init(wrappedValue: nil) }
        return try .init(from: superDecoder(forKey: key))
    }
}
