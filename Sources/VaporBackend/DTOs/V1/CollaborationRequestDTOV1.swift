import Vapor

/// An invitation to another backend profile for one collection and a nonempty permission list.
struct CollaborationInvitationDTOV1: Content {
    let inviteeID: UUID
    let collectionID: UUID
    let permissions: [CollaborationPermissionDTOV1]
}
/// The new invitation permissions and the previous permissions used to detect stale edits.
struct CollaborationRoleUpdateDTOV1: Content {
    let permissions: [CollaborationPermissionDTOV1]
    let previousPermissions: [CollaborationPermissionDTOV1]
}
