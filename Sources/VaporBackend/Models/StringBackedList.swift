enum StringBackedList {
    /// Reads a comma-separated list, falling back to legacy array values when absent.
    ///
    /// - Parameters:
    ///   - value: Optional comma-separated text.
    ///   - fallback: Values to return when the text is absent or empty.
    /// - Returns: Trimmed nonempty entries, or the unchanged fallback array.
    /// - Note: Parsing preserves case and duplicates. It does not normalize fallback values.
    static func parse(_ value: String?, fallback: [String] = []) -> [String] {
        guard let value, !value.isEmpty else {
            return fallback
        }

        return value
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Builds normalized comma-separated text from list values.
    ///
    /// - Parameter values: Entries to store.
    /// - Returns: Lowercase, trimmed, nonempty entries joined by commas.
    /// - Note: Entries containing commas will be split when parsed later.
    static func serialize(_ values: [String]) -> String {
        values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
    }
}
