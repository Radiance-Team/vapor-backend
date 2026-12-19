import Fluent
import FluentSQL

extension QueryBuilder {
    /// Adds random database ordering to a Fluent query.
    ///
    /// - Returns: This query builder for chaining, including a subsequent limit.
    /// - Important: Requires a SQL database supporting `RANDOM()`, such as PostgreSQL.
    ///   Use without preceding sort terms to randomize the entire result order.
    @discardableResult
    func sortRandomly() -> Self {
        sort(.sql(SQLFunction("RANDOM")))
    }
}
