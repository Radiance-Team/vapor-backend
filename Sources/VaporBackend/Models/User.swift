import Fluent
import Vapor
import Foundation

/// A backend profile, with public identity fields and private account access.
///
/// ## Overview
///
/// Profiles may exist without a Clerk link. Ownership and artist credit use the backend UUID.
final class User: Model, Authenticatable, @unchecked Sendable {
    static let schema = "users"
    
    @ID
    var id: UUID?

    /// Imported profiles can exist before their owner has a Clerk account.
    @OptionalField(key: "clerk_id")
    var clerkID: String?

    @OptionalField(key: "access_role")
    var storedAccessRole: AccessRole?

    var accessRole: AccessRole {
        get { storedAccessRole ?? .member }
        set { storedAccessRole = newValue }
    }

    /// Whether this linked account has administrative access.
    var isAdmin: Bool {
        guard let clerkID, !clerkID.isEmpty else { return false }
        return accessRole == .admin || Constants.adminClerkIDs.contains(clerkID)
    }

    /// Whether this linked account can moderate catalog submissions.
    var isModerator: Bool {
        guard let clerkID, !clerkID.isEmpty else { return false }
        return isAdmin || accessRole == .moderator
    }

    /// Whether this team member has the linked identity required to manage API keys.
    var canManageAPIKeys: Bool {
        isTeamMember && clerkID?.isEmpty == false
    }

    @Field(key: "name")
    var name: String

    @Field(key: "image_url")
    var imageURL: URL

    @Field(key: "color")
    var color: String

    @Field(key: "order")
    var order: Int?

    @Field(key: "primary_role")
    var primaryRole: Role?

    @Field(key: "roles")
    var roles: [Role]

    @Field(key: "long_description")
    var longDescription: String?

    @Field(key: "short_description")
    var shortDescription: String?
    
    @Group(key: "socials")
    var socials: Socials

    @Field(key: "is_team_member")
    var isTeamMember: Bool

    @Field(key: "is_verified_artist")
    var isVerifiedArtist: Bool

    @Field(key: "authorized_publishers")
    var authorizedPublishers: [UUID]
    
    @Siblings(through: WallpaperArtistPivot.self, from: \.$artist, to: \.$wallpaper)
    var wallpapers: [Wallpaper]
    
    /// Finds distinct collections containing this profile's credited wallpapers.
    ///
    /// - Parameter db: The database containing the catalog relationships.
    /// - Returns: Collections containing artist credit, including unpublished content.
    /// - Throws: A database or missing-ID error.
    /// - Note: This reports credit, not collections owned by the profile. No display order is guaranteed.
    func collections(on db: any Database) async throws -> [WallpaperCollection] {
        try await self.$wallpapers.load(on: db)
        let wallpapers = try await $wallpapers.get(on: db)
        let collections = try await wallpapers.asyncMap { wallpaper in
            try await wallpaper.$collections.load(on: db)
            return try await wallpaper.$collections.get(on: db)
        }
        let flattenedCollections: [WallpaperCollection] = collections.flatMap({ $0 })
        
        var setCollections: [WallpaperCollection] = []
        
        // swiftlint:disable line_length
        for collection in flattenedCollections where try !setCollections.contains(where: { try $0.requireID() == collection.requireID() }) {
            setCollections.append(collection)
        }
        // swiftlint:enable line_length
        
        return setCollections
    }
    
    init() { }
    
    init(
        id: UUID? = nil,
        clerkID: String? = nil,
        name: String,
        imageURL: URL,
        color: String,
        order: Int? = nil,
        primaryRole: Role? = nil,
        roles: [Role] = [],
        longDescription: String? = nil,
        shortDescription: String? = nil,
        socials: Socials = Socials(),
        isTeamMember: Bool = false,
        isVerifiedArtist: Bool = false,
        authorizedPublishers: [UUID] = []
    ) {
        self.id = id
        self.storedAccessRole = .member
        self.clerkID = clerkID
        self.name = name
        self.imageURL = imageURL
        self.color = color
        self.order = order
        self.primaryRole = primaryRole
        self.roles = roles
        self.longDescription = longDescription
        self.shortDescription = shortDescription
        self.socials = socials
        self.isTeamMember = isTeamMember
        self.isVerifiedArtist = isVerifiedArtist
        self.authorizedPublishers = authorizedPublishers
    }
    
    /// Builds a profile response with retained legacy publisher details.
    ///
    /// - Parameter db: The database used to resolve saved authorized-publisher UUIDs.
    /// - Returns: Public profile fields and available authorized-publisher profiles, excluding private access roles and keys.
    /// - Throws: A database error when publisher profiles cannot be loaded.
    /// - Note: Authorized publishers are legacy metadata and do not grant collaboration permissions.
    ///
    /// ## See Also
    /// - ``toPublicDTO()``
    func toUserDTO(on db: any Database) async throws -> UserDTOV1 {
        let publisherUsers = try await User.query(on: db)
            .filter(\.$id ~~ authorizedPublishers)
            .all()
            .map({ $0.toPublicDTO() })
        
        return .init(
            id: id,
            name: name,
            imageURL: imageURL,
            color: color,
            longDescription: longDescription,
            shortDescription: shortDescription,
            order: order,
            primaryRole: primaryRole,
            roles: roles,
            socials: socials.toDTO(),
            isVerifiedArtist: isVerifiedArtist,
            authorizedPublishers: publisherUsers
        )
    }
    
    /// Builds the public profile representation without loading related profiles.
    ///
    /// - Returns: Public profile fields with `authorizedPublishers` omitted and no private access role or keys.
    ///
    /// ## See Also
    /// - ``toUserDTO(on:)``
    func toPublicDTO() -> UserDTOV1 {
        return .init(
            id: id,
            name: name,
            imageURL: imageURL,
            color: color,
            longDescription: longDescription,
            shortDescription: shortDescription,
            order: order,
            primaryRole: primaryRole,
            roles: roles,
            socials: socials.toDTO(),
            isVerifiedArtist: isVerifiedArtist,
            authorizedPublishers: nil
        )
    }
}
