import Vapor

/// A profile’s effective authorization role and API-key eligibility.
struct UserAccessResponseDTOV1: Content {
    let id: UUID
    let accessRole: AccessRole
    let canManageAPIKeys: Bool
}

/// The private authorization role assigned by an administrator.
struct UserAccessRequestDTOV1: Content {
    let accessRole: AccessRole
}

/// Public team membership and titles assigned by an administrator.
struct UserTeamRequestDTOV1: Content {
    let isTeamMember: Bool
    let roles: [Role]
    let primaryRole: Role?
    let order: Int?
}

/// The public artist-verification flag assigned by an administrator.
struct UserVerifiedArtistRequestDTOV1: Content {
    let isVerifiedArtist: Bool
}
