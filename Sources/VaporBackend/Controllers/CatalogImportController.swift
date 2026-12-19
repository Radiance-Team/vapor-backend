import Fluent
import Vapor

/// Serves the administrator-only historical import API while import mode is enabled.
struct CatalogImportController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let imports = routes.grouped(Authenticator()).grouped("admin", "import")
        imports.get(use: capabilities)
        imports.get("identities", ":clerkID", use: identity)
        imports.on(.POST, "users", body: .collect(maxSize: "2mb"), use: profile)
        imports.on(.POST, "collections", body: .collect(maxSize: "20mb"), use: collection)
    }

    private func authorize(_ req: Request, namespace: String? = nil) throws -> User {
        let actor = try Authorization.requireAdmin(req)
        guard Environment.get("CATALOG_IMPORT_ENABLED") == "true" else {
            throw Abort(.serviceUnavailable, reason: "Catalog import is disabled")
        }
        if let namespace, !ImportRecord.validNamespace(namespace) {
            throw Abort(.badRequest, reason: "Invalid import namespace")
        }
        return actor
    }

    /// GET /v1/admin/import Reports the enabled historical import API version.
    ///
    /// - Parameter req: An administrator request while import mode is enabled.
    /// - Returns: The supported import version.
    /// - Throws: HTTP 503 when import mode is disabled, or authorization errors otherwise.
    func capabilities(req: Request) async throws -> CatalogImportCapabilitiesDTOV1 {
        _ = try authorize(req)
        return CatalogImportCapabilitiesDTOV1(version: 2)
    }

    /// POST /v1/admin/import/users Imports or reuses a historical artist profile.
    ///
    /// ## Request Body
    /// A ``CatalogImportProfileRequestDTOV1`` containing a stable profile UUID, source namespace,
    /// external ID, public profile fields, verification flag, and optional Clerk ID.
    ///
    /// - Parameter req: An administrator request containing the import data while import mode is enabled.
    /// - Returns: ``CatalogImportProfileResponseDTOV1`` containing the profile and creation/reuse status.
    /// - Throws: Input, replay-conflict, identity-verification, or authorization errors.
    /// - Important: See ``CatalogImport/profile(_:actor:req:)`` for replay and linking limits.
    func profile(req: Request) async throws -> CatalogImportProfileResponseDTOV1 {
        let input = try req.content.decode(CatalogImportProfileRequestDTOV1.self)
        let actor = try authorize(req, namespace: input.namespace)
        return try await CatalogImport.profile(input, actor: actor, req: req)
    }

    /// GET /v1/admin/import/identities/:clerkID Finds a backend profile linked to a Clerk account.
    ///
    /// ## Path Parameters
    /// - `clerkID`: A Clerk account ID starting with `user_`, at most 255 UTF-8 bytes.
    ///
    /// - Parameter req: An administrator request while import mode is enabled, with a `user_` Clerk ID.
    /// - Returns: A ``CatalogImportIdentityResponseDTOV1`` whose `profile` is absent when no backend link exists.
    /// - Throws: Input, import-gate, or authorization errors.
    /// - Important: This checks backend links, not the remote Clerk tenant.
    func identity(req: Request) async throws -> CatalogImportIdentityResponseDTOV1 {
        _ = try authorize(req)
        guard let subject = req.parameters.get("clerkID"), subject.hasPrefix("user_"), subject.utf8.count <= 255 else {
            throw Abort(.badRequest)
        }
        let user = try await User.query(on: req.db).filter(\.$clerkID == subject).first()
        return CatalogImportIdentityResponseDTOV1(profile: user?.toPublicDTO())
    }

    /// POST /v1/admin/import/collections Imports or reuses a historical collection and its wallpapers.
    ///
    /// ## Request Body
    /// A ``CatalogImportCollectionRequestDTOV1`` containing source receipts, an ownerless collection,
    /// and wallpaper records with stable UUIDs. Dates use Unix seconds.
    ///
    /// - Parameter req: An administrator request containing the import data while import mode is enabled.
    /// - Returns: HTTP 200 with ``CatalogImportCollectionResponseDTOV1`` encoded with Unix-second dates.
    /// - Throws: Input, replay-conflict, missing-artist, or authorization errors.
    /// - Important: See ``CatalogImport/collection(_:actor:on:)`` for ownership and consent limits.
    func collection(req: Request) async throws -> Response {
        let input = try req.content.decode(CatalogImportCollectionRequestDTOV1.self, using: JSONDecoder.custom(dates: .secondsSince1970))
        let actor = try authorize(req, namespace: input.namespace)
        let result = try await CatalogImport.collection(input, actor: actor, on: req.db)
        let response = Response(status: .ok)
        try response.content.encode(result, using: JSONEncoder.custom(dates: .secondsSince1970))
        return response
    }
}
