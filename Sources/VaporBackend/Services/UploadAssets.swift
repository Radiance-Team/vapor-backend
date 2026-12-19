import Fluent
import Foundation
import Vapor
import SystemPackage

/// Manages images owned by backend profiles.
///
/// ## Overview
///
/// Use this service to upload images or remove registered uploads. Catalog and profile
/// writes use ``validate(_:ownerID:existingURLs:on:)`` before accepting image references.
enum UploadAssets {
    /// Uploads a processed image for the authenticated profile.
    ///
    /// - Parameters:
    ///   - req: A request authenticated as the image owner.
    ///   - file: Image bytes with an optional filename or content type.
    ///   - processing: The image treatment to apply, or `nil` to let ``ImageProcessing``
    ///     choose the default from `IMAGE_PROCESSING_DEFAULT_POLICY`.
    /// - Returns: The uploaded image's provider ID and delivery variants.
    /// - Throws: An authentication, image-processing, storage, or database error, or HTTP 409
    ///   if cleanup removed the upload before it could finish.
    /// - Important: A failed attempt can leave a registered upload requiring cleanup.
    ///   Uploading alone does not attach the image to a profile or wallpaper.
    ///
    /// ## See Also
    /// - ``ImageProcessing``
    static func upload(req: Request, file: File, processing: ImageProcessing.Policy? = nil) async throws -> CloudflareImages.Image {
        let user = try req.auth.require(User.self)
        let asset = UploadAsset(ownerID: try user.requireID())
        try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard try await User.find(user.id, on: db) != nil else { throw Abort(.unauthorized) }
            try await asset.create(on: db)
        }
        // A durable provider ID exists before upload, including ambiguous failures.
        let fileExtension: String
        if let ext = file.extension, !ext.isEmpty {
            fileExtension = ext
        } else if let mime = file.contentType {
            fileExtension = mime.subType
        } else if let mime = req.headers.contentType {
            fileExtension = mime.subType
        } else {
            fileExtension = "jpg"
        }

        let tempDir = FileManager.default.temporaryDirectory
        let inputURL = tempDir.appendingPathComponent(UUID().uuidString + "." + fileExtension)

        let outputURL = tempDir.appendingPathComponent(UUID().uuidString + "." + fileExtension)

        defer {
            try? FileManager.default.removeItem(at: inputURL)
            try? FileManager.default.removeItem(at: outputURL)
        }
        try await file.data.write(toFileAt: FilePath(inputURL.path(percentEncoded: false)))
        try ImageProcessing.process(inputPath: inputURL.path, outputPath: outputURL.path, policy: processing)

        // Start the cleanup grace period after processing, immediately before upload.
        try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard let current = try await UploadAsset.find(asset.id, on: db),
                  current.state == .uploading, try await User.find(current.ownerID, on: db) != nil else {
                throw Abort(.conflict, reason: "Upload was already removed")
            }
            current.uploadStartedAt = .now
            try await current.save(on: db)
        }
        let cloudflareResponse = try await CloudflareImages.upload(fileURL: outputURL, providerID: asset.providerID, req: req)

        let ready = try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard let current = try await UploadAsset.find(asset.id, on: db),
                  current.state == .uploading, try await User.find(current.ownerID, on: db) != nil else {
                return false
            }
            current.state = .ready
            try await current.save(on: db)
            return true
        }
        if !ready {
            // Cleanup won the race. Never restore ready or reattach late-success bytes.
            try await UploadAssets.deleteFromProvider(asset, req: req)
            throw Abort(.conflict, reason: "Upload was already removed")
        }
        return cloudflareResponse
    }

    /// Finds the shared image ID in a Cloudflare delivery URL.
    ///
    /// - Parameter url: A delivery URL in the form `https://imagedelivery.net/account/id/variant`.
    /// - Returns: The image ID, or `nil` when the host or path shape does not match.
    /// - Note: This only extracts an identifier, without validating ownership or the URL scheme.
    static func providerID(_ url: URL) -> String? {
        guard url.host?.lowercased() == "imagedelivery.net", url.pathComponents.count == 4 else { return nil }
        return url.pathComponents[2]
    }
    /// Checks whether a profile may use the supplied image URLs.
    ///
    /// - Parameters:
    ///   - urls: The new image references, all of which must use HTTPS.
    ///   - ownerID: The acting profile's backend UUID.
    ///   - existingURLs: Exact URLs already saved on the resource the caller may edit.
    ///   - db: The transaction used to save that resource.
    /// - Throws: HTTP 400 for non-HTTPS URLs, or HTTP 403 for Cloudflare images that are not
    ///   ready uploads owned by this profile.
    /// - Important: Hold the owner's user-row lock. Supply `existingURLs` from the saved
    ///   resource, never from request input. Other HTTPS hosts do not receive ownership checks.
    ///
    /// ## See Also
    /// - ``DatabaseRows/lock(_:id:on:)``
    static func validate(_ urls: [URL], ownerID: UUID, existingURLs: [URL] = [], on db: any Database) async throws {
        for url in urls {
            guard url.scheme == "https" else { throw Abort(.badRequest, reason: "Image URLs must use HTTPS") }
            guard let id = providerID(url) else { continue }
            let asset = try await UploadAsset.query(on: db).filter(\.$providerID == id).first()
            // Existing catalog URLs may predate the registry, so retaining them does not establish ownership.
            if asset == nil, existingURLs.contains(url) { continue }
            guard let asset, asset.ownerID == ownerID, asset.state == .ready else {
                throw Abort(.forbidden, reason: "Choose one of your completed uploads")
            }
        }
    }
    /// Checks whether a registered image is still used by a profile or wallpaper.
    ///
    /// - Parameters:
    ///   - asset: The registered upload to check.
    ///   - db: The database containing image references.
    /// - Returns: `true` if any profile image or wallpaper image/thumbnail uses the provider ID.
    /// - Throws: A database error if references cannot be checked.
    static func referenced(_ asset: UploadAsset, on db: any Database) async throws -> Bool {
        // Match by provider ID rather than variant so thumbnails and public URLs both protect bytes.
        if try await User.query(on: db).all().contains(where: { providerID($0.imageURL) == asset.providerID }) { return true }
        return try await Wallpaper.query(on: db).all().contains {
            providerID($0.imageURL) == asset.providerID || providerID($0.proxyImageURL) == asset.providerID
        }
    }

    /// Marks an unreferenced upload as eligible for provider deletion.
    ///
    /// - Parameters:
    ///   - asset: The upload whose ownership the caller has already checked.
    ///   - db: The cleanup transaction holding its owner's user-row lock.
    /// - Throws: HTTP 409 if the image is referenced or its upload grace period has not expired.
    private static func prepareDeletion(_ asset: UploadAsset, on db: any Database) async throws {
        guard try await !referenced(asset, on: db) else {
            throw Abort(.conflict, reason: "Remove this image from profiles and wallpapers before deleting it")
        }
        guard asset.state != .uploading || (asset.uploadStartedAt ?? asset.createdAt) < Date().addingTimeInterval(-3600) else {
            throw Abort(.conflict, reason: "Upload is still in progress")
        }
        asset.state = .deleting
        try await asset.save(on: db)
    }

    /// Finishes provider cleanup for an upload already marked for deletion.
    ///
    /// - Parameters:
    ///   - asset: An upload whose cleanup has already been authorized.
    ///   - req: The request supplying storage credentials, HTTP client, and database.
    /// - Returns: The original provider response.
    /// - Throws: A storage or database error, after which cleanup can still be retried.
    @discardableResult
    private static func deleteFromProvider(_ asset: UploadAsset, req: Request) async throws -> ClientResponse {
        let response = try await CloudflareImages.delete(providerID: asset.providerID, req: req)
        asset.state = .deleted
        try await asset.save(on: req.db)
        return response
    }

    /// Removes a profile's avatar and cleans up its remaining uploads.
    ///
    /// - Parameters:
    ///   - user: The authenticated profile to remove.
    ///   - req: The account-deletion request.
    /// - Throws: HTTP 409 if the profile still owns work, has artist credit, or has an image
    ///   that is referenced or still uploading. Also propagates storage and database failures.
    /// - Important: This does not delete the account. A storage failure may leave the avatar
    ///   cleared and some uploads deleted, so retry cleanup before deleting the profile.
    ///
    /// ## See Also
    /// - ``requireAccountCleanup(userID:on:)``
    static func cleanUpForAccountDeletion(user: User, req: Request) async throws {
        let assets = try await req.db.transaction { db in
            try await DatabaseRows.lock(User.self, id: user.requireID(), on: db)
            guard let current = try await User.find(user.id, on: db) else { throw Abort(.unauthorized) }
            let id = try current.requireID()
            guard try await current.$wallpapers.get(on: db).isEmpty,
                  try await Wallpaper.query(on: db).filter(\.$ownerID == id).count() == 0,
                  try await WallpaperCollection.query(on: db).filter(\.$ownerID == id).count() == 0 else {
                throw Abort(.conflict, reason: "Remove owned work and attribution before deleting an account")
            }
            let assets = try await UploadAsset.query(on: db)
                .filter(\.$ownerID == id).filter(\.$state != .deleted).all()
            // Clear the avatar and check other references atomically so a failed check rolls back the change.
            current.imageURL = URL(string: "about:blank")!
            try await current.save(on: db)
            for asset in assets {
                try await prepareDeletion(asset, on: db)
            }
            try await FirebaseReplication.enqueueUser(id: id, on: db)
            return assets
        }
        for asset in assets { try await deleteFromProvider(asset, req: req) }
    }

    /// Checks that a profile has no unfinished upload cleanup.
    ///
    /// - Parameters:
    ///   - userID: The profile about to be deleted.
    ///   - db: The final account-deletion transaction.
    /// - Throws: HTTP 409 if any registered upload is not deleted, or a database error.
    /// - Important: Call while holding the user's row lock, immediately before account deletion.
    static func requireAccountCleanup(userID: UUID, on db: any Database) async throws {
        guard try await UploadAsset.query(on: db).filter(\.$ownerID == userID)
            .filter(\.$state != .deleted).count() == 0 else {
            throw Abort(.conflict, reason: "Finish or remove your remaining uploads before deleting your account")
        }
    }
}
