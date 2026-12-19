import Vapor

/// A nonblank moderation rejection reason, limited to 4,000 characters after trimming.
struct CollectionRejectionDTOV1: Content { let reason: String }
