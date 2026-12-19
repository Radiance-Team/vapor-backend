import Vapor

struct CatalogImportProfileRequestDTOV1: Content {
    let namespace: String
    let externalID: String
    let profile: ImportedUserRequestDTOV1
    let isVerifiedArtist: Bool
    let clerkID: String?
}

struct CatalogImportWallpaperRequestDTOV1: Content {
    let externalID: String
    let wallpaper: WallpaperDTOV1
}

struct CatalogImportCollectionRequestDTOV1: Content {
    let namespace: String
    let externalID: String
    let collection: WallpaperCollectionDTOV1
    let wallpapers: [CatalogImportWallpaperRequestDTOV1]
    let recoveryNotes: [String]?
}

struct CatalogImportProfileResponseDTOV1: Content {
    let status: String
    let profile: UserDTOV1
    var clerkID: String? = nil
}

struct CatalogImportIdentityResponseDTOV1: Content {
    let profile: UserDTOV1?
}

struct CatalogImportCollectionResponseDTOV1: Content {
    let status: String
    let collection: WallpaperCollectionDTOV1
}

struct CatalogImportCapabilitiesDTOV1: Content {
    let version: Int
}
