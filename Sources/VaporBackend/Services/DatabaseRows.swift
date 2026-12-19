import Fluent
import FluentSQL
import Vapor

/// Coordinates reads and writes that share a database transaction.
enum DatabaseRows {
    /// Requests a consistent snapshot for the current transaction.
    ///
    /// - Parameters:
    ///   - db: An active PostgreSQL transaction, before its first read or write.
    ///   - readOnly: Whether the transaction must reject writes.
    /// - Throws: A database error, or HTTP 500 if `db` does not support SQL.
    /// - Important: Call before any queries. Use the same transaction for subsequent reads and writes.
    static func beginSnapshot(on db: any Database, readOnly: Bool = false) async throws {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        if readOnly {
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY").run()
        } else {
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ").run()
        }
    }

    /// Locks an existing model row for the current transaction.
    ///
    /// - Parameters:
    ///   - model: The model type containing the row.
    ///   - id: The row's backend UUID.
    ///   - db: The active PostgreSQL transaction.
    /// - Throws: A database error, or HTTP 500 if `db` does not support SQL.
    /// - Important: A missing row is not an error. Re-read and check existence afterward,
    ///   using this same transaction. The lock lasts until the transaction finishes.
    static func lock<M: Model>(_ model: M.Type, id: UUID, on db: any Database) async throws where M.IDValue == UUID {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        try await sql.select().column("id").from(M.schema)
            .where("id", .equal, id).for(.update).run()
    }

    /// Acquires the shared worker lock for a model's table without waiting.
    ///
    /// - Parameters:
    ///   - model: The model whose table coordinates worker activity.
    ///   - db: The active PostgreSQL transaction.
    /// - Throws: PostgreSQL `55P03` when the lock is unavailable, other database failures,
    ///   or HTTP 500 if `db` does not support SQL.
    /// - Important: Call before the transaction's first query. Handle lock failure outside
    ///   the transaction because a failed transaction cannot be reused.
    static func lockTable<M: Model>(_ model: M.Type, on db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        try await sql.raw("LOCK TABLE \(ident: M.schema) IN SHARE UPDATE EXCLUSIVE MODE NOWAIT").run()
    }

    /// Locks existing rows in a consistent order for the current transaction.
    ///
    /// - Parameters:
    ///   - model: The model type containing the rows.
    ///   - ids: The backend UUIDs to lock, ignoring duplicates.
    ///   - db: The active PostgreSQL transaction.
    /// - Throws: A database error, or HTTP 500 if `db` does not support SQL.
    /// - Important: Check that the rows exist after locking them and use the same transaction for subsequent changes.
    static func lock<M: Model>(_ model: M.Type, ids: [UUID], on db: any Database) async throws where M.IDValue == UUID {
        for id in Set(ids).sorted(by: { $0.uuidString < $1.uuidString }) {
            try await lock(model, id: id, on: db)
        }
    }
}
