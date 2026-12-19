import Foundation
import JWTKit
import Vapor

/// The Firestore destination and service-account credentials used for outbound replication.
///
/// - Important: Private keys and configuration values must not be included in diagnostic output.
struct FirebaseTransportConfiguration: Sendable {
    let projectID: String
    let databaseID: String
    let clientEmail: String
    let privateKey: String
    /// Reads service-account credentials and optional destination overrides.
    ///
    /// - Returns: Configuration from `FIREBASE_SERVICE_ACCOUNT_JSON`, with optional `FIREBASE_PROJECT_ID` and `FIREBASE_DATABASE_ID` overrides.
    /// - Throws: Decoding or destination-validation errors. No network request is made.
    static func fromEnvironment() throws -> Self {
        guard let json = Environment.get("FIREBASE_SERVICE_ACCOUNT_JSON") else {
            throw Abort(.internalServerError, reason: "Replication credentials not configured")
        }
        let data = Data(base64Encoded: json.filter { !$0.isWhitespace }) ?? Data(json.utf8)
        let account = try JSONDecoder().decode(ServiceAccount.self, from: data)
        let projectID = Environment.get("FIREBASE_PROJECT_ID").flatMap { $0.isEmpty ? nil : $0 } ?? account.projectID
        let databaseID = Environment.get("FIREBASE_DATABASE_ID").flatMap { $0.isEmpty ? nil : $0 } ?? "(default)"
        guard !projectID.isEmpty, !projectID.contains("/"), !databaseID.isEmpty, !databaseID.contains("/") else {
            throw Abort(.internalServerError, reason: "Invalid replication destination")
        }
        return .init(projectID: projectID, databaseID: databaseID, clientEmail: account.clientEmail, privateKey: account.privateKey)
    }
    /// The service-account JSON fields required to sign OAuth assertions.
    private struct ServiceAccount: Decodable {
        let projectID: String
        let clientEmail: String
        let privateKey: String
        enum CodingKeys: String, CodingKey {
            case projectID = "project_id"
            case clientEmail = "client_email"
            case privateKey = "private_key"
        }
    }
    /// The Firestore resource prefix for document names in the configured database.
    var documentsPrefix: String { "projects/\(projectID)/databases/\(databaseID)/documents" }
}

/// A remote failure retaining only the HTTP status for safe retry diagnostics.
struct FirebaseHTTPFailure: Error {
    let status: HTTPResponseStatus
}

/// One Firestore commit operation: a masked document update or an explicit deletion.
struct FirestoreWrite: Encodable, Sendable {
    var update: MirrorDocument?
    var delete: String?
    var currentDocument: FirestorePrecondition?
    var updateMask: FirestoreUpdateMask?
}
/// The exact field paths an update may replace, preserving unmanaged fields.
struct FirestoreUpdateMask: Encodable, Sendable {
    let fieldPaths: [String]
}
/// A Firestore existence or update-time condition used to prevent stale marker commits.
struct FirestorePrecondition: Encodable, Sendable {
    var exists: Bool?
    var updateTime: String?
}

/// Delivers Firestore REST commits with managed-field masks and permanent generation markers.
///
/// - Important: This transport never enumerates remote documents or deletes unknown children.
struct FirestoreReplicationTransport: FirebaseReplicationTransport {
    let client: any Client
    let configuration: FirebaseTransportConfiguration
    /// An optional token source for controlled integrations or tests, defaulting to service-account OAuth.
    var tokenProvider: (@Sendable () async throws -> String)?

    /// Delivers a projection unless a marker already records newer or completed work.
    ///
    /// - Parameter projection: Canonical data with a worker-assigned delivery generation.
    /// - Throws: Authentication, HTTP, decoding, path-validation, or atomic batch-limit errors.
    /// - Important: Updates are atomic and limited to 450 changed documents. Explicit deletions use batches of at most 450 paths with resumable markers.
    func reconcile(_ projection: FirebaseProjection) async throws {
        guard !projection.documents.isEmpty || !projection.deletePaths.isEmpty else { return }
        let token: String
        if let tokenProvider { token = try await tokenProvider() } else { token = try await accessToken() }
        // A permanent marker both fences delayed requests and survives deletion of the public root.
        let markerPath = "BackendReplication/" + SHA256.hash(data: Data(projection.root.utf8)).map { String(format: "%02x", $0) }.joined()
        let marker = try await readMarker(path: markerPath, token: token)
        if let generation = marker?.generation,
           generation > projection.generation || (generation == projection.generation && marker?.incomplete != true) {
            return
        }
        var scoped = projection
        // A root withdrawal also removes paths recorded by earlier successful publications,
        // including wallpapers detached since then. Never enumerate or sweep unknown children.
        let removesRoot = projection.deletePaths.contains(projection.root)
        if removesRoot {
            scoped.deletePaths = [projection.root] + Set(projection.deletePaths + (marker?.managedPaths ?? []))
                .subtracting([projection.root]).sorted()
        }
        var fingerprints = marker?.fingerprints ?? [:]
        for path in scoped.deletePaths { fingerprints.removeValue(forKey: Self.pathKey(path)) }
        if !projection.documents.isEmpty {
            scoped = FirebaseProjection(root: projection.root, documents: try projection.documents.filter { document in
                let key = Self.pathKey(document.name)
                let digest = try Self.fingerprint(document)
                let changed = fingerprints[key] != digest
                fingerprints[key] = digest
                return changed
            }, childCollection: projection.childCollection, generation: projection.generation)
        }
        let writes = try Self.writes(for: scoped, prefix: configuration.documentsPrefix)
        var knownPaths = Set(marker?.managedPaths ?? []).union(projection.documents.map(\.name))
        if removesRoot { knownPaths.formUnion(projection.deletePaths) }
        else { knownPaths.subtract(projection.deletePaths) }
        let managedPaths = knownPaths.sorted()
        if projection.deletePaths.isEmpty {
            try await commit(writes, markerPath: markerPath, marker: marker,
                generation: projection.generation, incomplete: false, managedPaths: managedPaths, fingerprints: fingerprints, token: token)
            return
        }
        // Only authorized deletion/withdrawal paths and recorded publications are batched.
        // No remote enumeration or sweep.
        // Retrying an incomplete generation can replay every explicit delete safely.
        var current = marker
        for offset in stride(from: 0, to: writes.count, by: 450) {
            if offset > 0 {
                current = try await readMarker(path: markerPath, token: token)
                guard current?.generation == projection.generation, current?.incomplete == true else { return }
            }
            let end = min(offset + 450, writes.count)
            let remainingPaths = removesRoot && end == writes.count ? [] : managedPaths
            try await commit(Array(writes[offset..<end]), markerPath: markerPath, marker: current,
                generation: projection.generation, incomplete: end < writes.count, managedPaths: remainingPaths, fingerprints: removesRoot && end == writes.count ? [:] : fingerprints, token: token)
        }
    }

    /// Reads a root’s permanent delivery marker, returning `nil` only for HTTP 404.
    private func readMarker(path: String, token: String) async throws -> Marker? {
        let response = try await send(method: .GET,
            url: Self.endpoint(path: "\(configuration.documentsPrefix)/\(path)"), token: token)
        if response.status == .notFound { return nil }
        try validate(response)
        return try response.content.decode(Marker.self)
    }

    /// Atomically commits document changes with a conditional generation-marker update.
    ///
    /// - Important: The marker’s observed update time, or required absence, prevents a delayed request from overwriting newer delivery.
    private func commit(_ changes: [FirestoreWrite], markerPath: String, marker: Marker?,
                        generation: Int, incomplete: Bool, managedPaths: [String], fingerprints: [String: String], token: String) async throws {
        var writes = changes
        writes.append(.init(update: .init(name: "\(configuration.documentsPrefix)/\(markerPath)",
            fields: ["generation": .init(integerValue: String(generation)), "incomplete": .boolean(incomplete),
                     "managed_paths": .strings(managedPaths),
                     "fingerprints": .init(mapValue: .init(fields: fingerprints.mapValues(MirrorValue.string)))]),
            currentDocument: marker.map { .init(updateTime: $0.updateTime) } ?? .init(exists: false)))
        // JSON is a conservative upper bound for these string-heavy projected documents.
        // Include the marker in both document and request checks before contacting Firestore.
        for write in writes {
            if let document = write.update, try JSONEncoder().encode(document).count > 1_048_000 {
                throw FirebaseReplicationBlocked(code: "document_byte_limit")
            }
        }
        let body = try JSONEncoder().encode(Commit(writes: writes))
        guard body.count <= 10_000_000 else {
            throw FirebaseReplicationBlocked(code: "request_byte_limit")
        }
        let response = try await send(method: .POST,
            url: Self.endpoint(path: configuration.documentsPrefix) + ":commit",
            token: token, body: body)
        try validate(response)
    }

    /// Converts a projection into scoped Firestore REST writes.
    ///
    /// - Parameters:
    ///   - projection: Updates or deletion paths beneath one allowed catalog root.
    ///   - prefix: The full Firestore database document prefix.
    /// - Returns: Fully qualified writes with managed-field masks for updates.
    /// - Throws: An error for invalid roots, out-of-scope paths, mixed updates and deletions, or more than 450 update documents.
    static func writes(for projection: FirebaseProjection, prefix: String) throws -> [FirestoreWrite] {
        let rootParts = projection.root.split(separator: "/", omittingEmptySubsequences: false)
        guard rootParts.count == 2, ["Collections", "QueuedCollections", "Team"].contains(String(rootParts[0])),
              FirebaseReplication.validDocumentID(String(rootParts[1])) else {
            throw Abort(.internalServerError, reason: "Invalid replication root")
        }
        let childPrefix = "\(projection.root)/Wallpapers/"
        /// Checks that a path identifies the root or one direct wallpaper document beneath it.
        func allowed(_ path: String) -> Bool {
            if path == projection.root { return true }
            guard rootParts[0] != "Team", path.hasPrefix(childPrefix) else { return false }
            let id = path.dropFirst(childPrefix.count)
            return FirebaseReplication.validDocumentID(String(id))
        }
        guard projection.documents.allSatisfy({ allowed($0.name) }),
              projection.deletePaths.allSatisfy(allowed),
              rootParts[0] != "QueuedCollections" || projection.documents.isEmpty,
              projection.documents.isEmpty || projection.deletePaths.isEmpty else {
            throw Abort(.internalServerError, reason: "Invalid explicit replication paths")
        }
        if !projection.deletePaths.isEmpty {
            return projection.deletePaths.map { .init(delete: "\(prefix)/\($0)") }
        }
        guard projection.documents.count <= 450 else {
            throw FirebaseReplicationBlocked(code: "publication_batch_limit")
        }
        for document in projection.documents {
            guard try JSONEncoder().encode(document).count <= 1_048_000 else {
                throw FirebaseReplicationBlocked(code: "document_byte_limit")
            }
        }
        return projection.documents.map {
            .init(update: .init(name: "\(prefix)/\($0.name)", fields: $0.fields),
                  updateMask: .init(fieldPaths: Self.managedFieldPaths($0.fields)))
        }
    }

    private static func pathKey(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func fingerprint(_ document: MirrorDocument) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(document)).map { String(format: "%02x", $0) }.joined()
    }

    /// Flattens nested maps into sorted leaf paths so unknown sibling fields survive updates.
    private static func managedFieldPaths(_ fields: [String: MirrorValue], prefix: String = "") -> [String] {
        fields.flatMap { key, value -> [String] in
            let path = prefix.isEmpty ? key : "\(prefix).\(key)"
            if let map = value.mapValue { return managedFieldPaths(map.fields, prefix: path) }
            return [path]
        }.sorted()
    }

    /// Builds a Firestore REST URL by percent-encoding each resource-path component.
    private static func endpoint(path: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let escaped = path.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: allowed)!
        }.joined(separator: "/")
        return "https://firestore.googleapis.com/v1/\(escaped)"
    }

    /// Sends an authenticated JSON request with a 20-second timeout, leaving response validation to the caller.
    private func send(method: HTTPMethod, url: String, token: String, body: Data? = nil) async throws -> ClientResponse {
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: token)
        headers.contentType = .json
        let buffer = body.map { ByteBuffer(bytes: $0) }
        return try await client.send(ClientRequest(method: method, url: URI(string: url), headers: headers,
                                                   body: buffer.map { .init(buffer: $0) }, timeout: .seconds(20)))
    }
    /// Accepts successful HTTP statuses and otherwise throws a status-only ``FirebaseHTTPFailure``.
    private func validate(_ response: ClientResponse) throws {
        guard (200..<300).contains(response.status.code) else {
            throw FirebaseHTTPFailure(status: response.status)
        }
    }
    /// Signs a one-hour service-account assertion and exchanges it for a datastore-scoped OAuth token.
    ///
    /// - Important: Tokens and signed assertions are never logged, and each delivery that needs credentials performs its own token exchange.
    private func accessToken() async throws -> String {
        let keys = JWTKeyCollection()
        await keys.add(rsa: try Insecure.RSA.PrivateKey(pem: configuration.privateKey), digestAlgorithm: .sha256)
        let claims = OAuthClaims(iss: .init(value: configuration.clientEmail),
            aud: .init(value: "https://oauth2.googleapis.com/token"),
            exp: .init(value: Date().addingTimeInterval(3_600)), iat: .init(value: .now))
        let assertion = try await keys.sign(claims)
        var form = URLComponents()
        form.queryItems = [
            .init(name: "grant_type", value: "urn:ietf:params:oauth:grant-type:jwt-bearer"),
            .init(name: "assertion", value: assertion)
        ]
        var headers = HTTPHeaders()
        headers.contentType = .urlEncodedForm
        let response = try await client.send(ClientRequest(method: .POST, url: "https://oauth2.googleapis.com/token",
            headers: headers, body: .init(buffer: ByteBuffer(string: form.percentEncodedQuery!)), timeout: .seconds(20)))
        try validate(response)
        return try response.content.decode(Token.self).accessToken
    }
    /// The Firestore commit request envelope.
    private struct Commit: Encodable {
        let writes: [FirestoreWrite]
    }
    /// A persistent generation marker and its Firestore update time for conditional commits.
    private struct Marker: Decodable {
        let fields: [String: MirrorValue]
        let updateTime: String
        /// The last recorded delivery generation, when valid.
        var generation: Int? { fields["generation"]?.integerValue.flatMap(Int.init) }
        /// Whether a deletion generation still has batches remaining and may be replayed.
        var incomplete: Bool { fields["incomplete"]?.booleanValue == true }
        /// Relative document paths from successful publications, absent in older markers.
        var managedPaths: [String] { fields["managed_paths"]?.arrayValue?.values.compactMap(\.stringValue) ?? [] }
        var fingerprints: [String: String] {
            fields["fingerprints"]?.mapValue?.fields.compactMapValues(\.stringValue) ?? [:]
        }
    }
    /// The OAuth response field needed for authenticated Firestore requests.
    private struct Token: Content {
        let accessToken: String
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
        }
    }
    /// The signed service-account claims requesting access to the datastore API.
    private struct OAuthClaims: JWTPayload {
        let iss: IssuerClaim
        let aud: AudienceClaim
        let exp: ExpirationClaim
        let iat: IssuedAtClaim
        var scope = "https://www.googleapis.com/auth/datastore"
        /// Rejects expired assertions when this payload is verified.
        func verify(using algorithm: some JWTAlgorithm) async throws { try exp.verifyNotExpired() }
    }
}
