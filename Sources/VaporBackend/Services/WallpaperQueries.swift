import Fluent
import FluentSQL

extension QueryBuilder where Model == Wallpaper {
    /// Restricts a wallpaper query to work in at least one approved collection.
    ///
    /// - Returns: The query builder with the public visibility restriction applied.
    /// - Note: Choose public-only DTO conversion separately because this does not restrict
    ///   the collection associations later included in a DTO.
    @discardableResult
    func publiclyVisible() -> Self {
        let memberships = WallpaperCollectionWallpaperPivot.query(on: database)
            .join(WallpaperCollection.self,
                  on: \WallpaperCollectionWallpaperPivot.$wallpaperCollection.$id == \WallpaperCollection.$id)
            .filter(WallpaperCollection.self, \.$isApproved == true)
            .field(\.$wallpaper.$id)
        return matchingIDs(memberships)
    }
    /// Restricts a wallpaper query to matches for every supplied search token.
    ///
    /// - Parameter tokens: Lowercase letter/number tokens from ``WallpaperSearch/tokens(from:)``.
    /// - Returns: The query builder matching tags, keywords, vision tags, artist names, or approved collection names.
    /// - Important: Apply ``publiclyVisible()`` separately. With no tokens, no search restriction is added.
    func matchingSearch(_ tokens: [String]) -> Self {
        group(.and) { tokenGroups in
            for token in tokens {
                let artists = WallpaperArtistPivot.query(on: database)
                    .join(User.self, on: \WallpaperArtistPivot.$artist.$id == \User.$id)
                    .filter(User.self, \.$name, .custom("ILIKE"), "%\(token)%")
                    .field(\.$wallpaper.$id)
                let collections = WallpaperCollectionWallpaperPivot.query(on: database)
                    .join(WallpaperCollection.self,
                          on: \WallpaperCollectionWallpaperPivot.$wallpaperCollection.$id == \WallpaperCollection.$id)
                    .filter(WallpaperCollection.self, \.$isApproved == true)
                    .filter(WallpaperCollection.self, \.$name, .custom("ILIKE"), "%\(token)%")
                    .field(\.$wallpaper.$id)
                tokenGroups.group(.or) { tokenGroup in
                    tokenGroup.matchingList(token, string: \.$tagsString, arrayColumn: "tags")
                    tokenGroup.matchingList(token, string: \.$keywordsString, arrayColumn: "keywords")
                    // Model-chosen terms match at word starts, so `car` never answers `scarlet`.
                    tokenGroup.filter(\.$visionTagsString, .custom("~*"), "\\m\(token)")
                    tokenGroup.matchingIDs(artists)
                    tokenGroup.matchingIDs(collections)
                }
            }
        }
    }

    /// Restricts this query to wallpaper IDs selected by a membership query.
    ///
    /// - Parameter membership: A query selecting only the wallpaper ID field.
    /// - Returns: This query with the selected IDs required for a match.
    @discardableResult
    private func matchingIDs<Membership: Fluent.Model>(_ membership: QueryBuilder<Membership>) -> Self {
        let select = SQLQueryConverter(delegate: WallpaperQueryConverter()).convert(membership.query)
        return filter(.path(Wallpaper.path(for: \.$id), schema: Wallpaper.schema),
                      .subset(inverse: false), DatabaseQuery.Value.sql(SQLGroupExpression(select)))
    }

    /// Restricts this query to a case-insensitive substring match in a stored list.
    ///
    /// - Parameters:
    ///   - token: The lowercase search token.
    ///   - string: The preferred comma-separated list column.
    ///   - arrayColumn: The legacy array column used when the preferred column is absent or empty.
    /// - Returns: This query with the list match required.
    @discardableResult
    private func matchingList(_ token: String, string: KeyPath<Wallpaper, OptionalFieldProperty<Wallpaper, String>>,
                              arrayColumn: String) -> Self {
        let pattern = "%\(token)%"
        return group(.or) { lists in
            lists.filter(string, .custom("ILIKE"), pattern)
            lists.group(.and) { fallback in
                fallback.group(.or) { $0.filter(string == nil).filter(string == "") }
                let text = SQLFunction("array_to_string", args: SQLColumn(arrayColumn, table: Wallpaper.schema),
                                       SQLLiteral.string(","))
                fallback.filter(.sql(SQLFunction("LOWER", args: text), SQLBinaryOperator.like, SQLBind(pattern)))
            }
        }
    }
}

/// Read-only conversion needs no custom schema data types.
struct WallpaperQueryConverter: SQLConverterDelegate {
    func customDataType(_ dataType: DatabaseSchema.DataType) -> (any SQLExpression)? { nil }
}
