import Vapor

struct Constants {
    static let adminClerkIDs: [String] = (Environment.get("CLERK_ADMIN_IDS") ?? "")
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
}
