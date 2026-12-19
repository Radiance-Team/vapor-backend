extension Sequence {
    /// Transforms each element with an asynchronous operation, preserving input order.
    ///
    /// - Parameter transform: The operation to perform on each element.
    /// - Returns: The transformed values in sequence order.
    /// - Throws: The first error thrown by `transform`, without processing any later elements.
    /// - Note: Operations run sequentially. This is not a parallel map.
    func asyncMap<T>(
        _ transform: (Element) async throws -> T
    ) async rethrows -> [T] {
        var values = [T]()

        for element in self {
            try await values.append(transform(element))
        }

        return values
    }
}
