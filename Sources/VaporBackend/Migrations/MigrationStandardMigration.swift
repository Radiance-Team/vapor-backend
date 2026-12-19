import Fluent

protocol Migratable {
    /// All migrations for a class
    @MigrationSetBuilder
    static var migrations: [any Migration] { get }
}

@resultBuilder
enum MigrationSetBuilder {
    static func buildBlock(_ components: any Migration...) -> [any Migration] {
        components
    }
}
