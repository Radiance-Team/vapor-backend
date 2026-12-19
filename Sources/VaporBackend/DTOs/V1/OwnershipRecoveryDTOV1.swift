import Vapor

/// The chosen backend owner UUID and the administrator’s recovery reason.
struct OwnershipRecoveryRequestDTOV1: Content {
    let ownerID: UUID
    let reason: String
}
/// A candidate resource or profile shown in ownership recovery.
struct OwnershipRecoveryChoiceDTOV1: Content {
    let id: UUID
    let name: String
    let imageURL: URL?
    let imageURLs: [URL]?
}
/// Ownerless work and eligible profile choices for ownership recovery.
struct OwnershipRecoveryOptionsDTOV1: Content {
    let collections: [OwnershipRecoveryChoiceDTOV1]
    let wallpapers: [OwnershipRecoveryChoiceDTOV1]
    let owners: [OwnershipRecoveryChoiceDTOV1]
    let collectionOwners: [OwnershipRecoveryChoiceDTOV1]
}
