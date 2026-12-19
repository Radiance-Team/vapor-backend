import Vapor

/// Importable public fields. Authentication and permission fields are deliberately absent.
struct ImportedUserRequestDTOV1: Content {
    let id: UUID?
    let name: String
    let imageURL: URL?
    let color: String?
    let longDescription: String?
    let shortDescription: String?
    let socials: SocialsDTOV1?
    let isTeamMember: Bool?
    let roles: [Role]?
    let primaryRole: Role?
    let order: Int?

    /// Creates an unsaved, unlinked member profile from public import fields.
    ///
    /// - Returns: A profile with a trimmed name and import defaults for any missing avatar, color, or team fields.
    /// - Throws: HTTP 400 for a blank name.
    /// - Note: This does not create a receipt, verify Clerk identity, or assign administrative access.
    func toModel() throws -> User {
        let name = self.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Abort(.badRequest, reason: "A user name is required") }
        return User(
            id: id, name: name, imageURL: imageURL ?? URL(string: "about:blank")!, color: color ?? "primary",
            order: order, primaryRole: primaryRole, roles: roles ?? [],
            longDescription: longDescription, shortDescription: shortDescription,
            socials: socials?.toFields() ?? Socials(), isTeamMember: isTeamMember ?? false
        )
    }
}
