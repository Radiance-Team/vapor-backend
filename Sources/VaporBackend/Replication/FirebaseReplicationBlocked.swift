/// Delivery needs an explicit prerequisite or operator repair, rather than timed retries.
/// Codes contain no credentials, source IDs, or public profile content.
struct FirebaseReplicationBlocked: Error, Sendable {
    let code: String
}
