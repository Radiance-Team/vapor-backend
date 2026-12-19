import Vapor

/// Permissions accepted and returned by the collaboration API.
enum CollaborationPermissionDTOV1: String, Codable, Sendable {
    case edit, submit, credit

    init(_ permission: CollaborationGrant.Permission) {
        switch permission {
        case .edit: self = .edit
        case .submit: self = .submit
        case .credit: self = .credit
        }
    }

    func toModel() -> CollaborationGrant.Permission {
        switch self {
        case .edit: return .edit
        case .submit: return .submit
        case .credit: return .credit
        }
    }
}
