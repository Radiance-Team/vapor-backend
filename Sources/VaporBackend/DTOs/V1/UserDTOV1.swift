import Fluent
import Vapor

struct UserDTOV1: Content {
    let id: UUID?
    let name: String
    let imageURL: URL?
    let color: String?
    let longDescription: String?
    let shortDescription: String?
    let order: Int?
    let primaryRole: Role?
    let roles: [Role]?
    let socials: SocialsDTOV1?
    let isVerifiedArtist: Bool
    var authorizedPublishers: [UserDTOV1]?

    func toModel() -> User {
        let model = User(
            name: name,
            imageURL: imageURL ?? URL(string: "https://www.w3schools.com/howto/img_avatar.png")!,
            color: color ?? "primary",
            order: order,
            primaryRole: primaryRole,
            roles: roles ?? [],
            longDescription: longDescription,
            shortDescription: shortDescription,
            socials: socials?.toFields() ?? Socials(),
            isVerifiedArtist: isVerifiedArtist
        )
        
        if let id {
            model.id = id
        }
            
        return model
    }
}
