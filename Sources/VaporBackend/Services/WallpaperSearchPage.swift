import Fluent
import FluentSQL
import Vapor

/// Public search pagination with an exact total and one matching scan for nonempty pages.
extension WallpaperSearch {
    /// Selects bounded page IDs and their exact total without repeating matching for nonempty pages.
    /// - Important: Use a read-only repeatable-read transaction for matching and any subsequent relationship reads.
    static func page(tokens: [String], request: PageRequest, on db: any Database) async throws -> Page<Wallpaper> {
        let query = Wallpaper.query(on: db)
            .publiclyVisible()
            .matchingSearch(tokens)
            .sort(\.$lastUpdateDate, .descending)
            .sort(\.$id)
        let page = max(request.page, 1)
        let per = min(max(request.per, 1), 100)
        let (offset, offsetOverflow) = (page - 1).multipliedReportingOverflow(by: per)
        let (_, endOverflow) = offset.addingReportingOverflow(per)
        guard !offsetOverflow && !endOverflow else {
            throw Abort(.badRequest, reason: "Search page is too large")
        }
        // If even the unfiltered table has no row at this offset, count matches without loading a page.
        if offset > 0,
           try await Wallpaper.query(on: query.database).field(\.$id).range(offset..<(offset + 1)).first() == nil {
            let total = try await query.count()
            return Page(items: [], metadata: .init(page: page, per: per, total: total))
        }
        return try await countedPage(query, page: page, per: per, offset: offset)
    }

    /// Use Fluent for matching and ordering, with SQLKit adding the window total missing from Fluent pagination.
    private static func countedPage(_ query: QueryBuilder<Wallpaper>, page: Int,
                                    per: Int, offset: Int) async throws -> Page<Wallpaper> {
        guard let sql = query.database as? any SQLDatabase,
              var select = SQLQueryConverter(delegate: WallpaperQueryConverter()).convert(query.query) as? SQLSelect else {
            throw Abort(.internalServerError)
        }
        // Count narrow IDs so PostgreSQL need not buffer full wallpaper metadata for every match.
        select.columns = [SQLColumn("id", table: Wallpaper.schema)]
        select.columns.append(SQLAlias(SearchTotal(), as: "__search_total"))
        select.limit = per
        select.offset = offset
        let builder = SQLSelectBuilder(on: sql)
        builder.select = select
        let rows = try await builder.all()
        // An empty later page has no row carrying the window total. Count in the same snapshot.
        let total: Int
        if let first = rows.first {
            total = try first.decode(column: "__search_total", as: Int.self)
        } else {
            total = offset == 0 ? 0 : try await query.count()
        }
        let ids = try rows.map { try $0.decode(column: "id", as: UUID.self) }
        let wallpapers: [Wallpaper]
        if ids.isEmpty {
            wallpapers = []
        } else {
            wallpapers = try await Wallpaper.query(on: query.database).filter(\.$id ~~ ids)
                .sort(\.$lastUpdateDate, .descending).sort(\.$id).all()
        }
        return Page(items: wallpapers, metadata: .init(page: page, per: per, total: total))
    }
}

/// Fixed window syntax with every search value passed as a Fluent/SQLKit bind.
private struct SearchTotal: SQLExpression {
    func serialize(to serializer: inout SQLSerializer) {
        SQLFunction("COUNT", args: SQLLiteral.all).serialize(to: &serializer)
        serializer.write(" OVER ()")
    }
}
