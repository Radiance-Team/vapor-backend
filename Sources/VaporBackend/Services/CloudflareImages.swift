import Foundation
import Vapor

/// Uploads and deletes images in the configured Cloudflare account.
///
/// ## Overview
///
/// Call ``UploadAssets`` for owned image operations. This adapter does not authorize
/// callers or register uploads.
enum CloudflareImages {
    /// Uploads an image file using a caller-assigned provider ID.
    ///
    /// - Parameters:
    ///   - fileURL: A readable local image file.
    ///   - providerID: The durable ID already assigned to this upload.
    ///   - req: The request whose HTTP client sends the upload.
    /// - Returns: The uploaded image's provider ID and delivery variants.
    /// - Throws: HTTP 503 if credentials are missing, HTTP 502 if the provider rejects the upload,
    ///   reports a failure, or returns an ID that differs from `providerID`, and HTTP 500 if a successful
    ///   response has no body, while file, transport, and response-decoding errors propagate to the caller.
    /// - Important: The caller owns registration and cleanup. An ambiguous failure may leave remote bytes.
    static func upload(fileURL: URL, providerID: String, req: Request) async throws -> Image {
        let (endpoint, token) = try configuration()
        let url = URI(string: endpoint)

        let imageData = try Data(contentsOf: fileURL)

        let boundary = "Boundary-\(UUID().uuidString)"

        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"id\"\r\n\r\n\(providerID)\r\n".utf8))
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\n".utf8))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(imageData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var buffer = req.byteBufferAllocator.buffer(capacity: body.count)
        buffer.writeBytes(body)

        var headers = HTTPHeaders()
        headers.add(name: "Authorization", value: "Bearer \(token)")
        headers.add(name: "Content-Type", value: "multipart/form-data; boundary=\(boundary)")

        var cfRequest = ClientRequest(method: .POST, url: url, headers: headers, body: .init(buffer: buffer))
        cfRequest.timeout = .seconds(20)
        let cfResponse = try await req.client.send(cfRequest)
        guard (200..<300).contains(cfResponse.status.code) else {
            throw Abort(.badGateway, reason: "The image could not be uploaded. Please try again")
        }

        guard let bodyBuffer = cfResponse.body else {
            throw Abort(.internalServerError, reason: "The image could not be uploaded. Please try again")
        }

        let jsonDecoder = JSONDecoder()
        jsonDecoder.dateDecodingStrategy = .iso8601

        let payload = try jsonDecoder.decode(ResponseBody.self, from: bodyBuffer)
        guard payload.success, payload.result.id == providerID else { throw Abort(.badGateway) }
        return payload.result
    }

    /// Deletes an image from the configured Cloudflare account.
    ///
    /// - Parameters:
    ///   - providerID: The provider image ID, not a delivery URL.
    ///   - req: The request whose HTTP client sends the deletion.
    /// - Returns: The original response. HTTP 404 is accepted as an already absent image.
    /// - Throws: HTTP 503 for missing credentials, or HTTP 502 if the provider does not confirm
    ///   deletion. Also propagates transport errors.
    /// - Warning: This does not check ownership or references. Use ``UploadAssets`` for application cleanup.
    static func delete(providerID: String, req: Request) async throws -> ClientResponse {
        let (endpoint, token) = try configuration()
        let response = try await req.client.delete(URI(string: "\(endpoint)/\(providerID)")) { request in
            request.headers.bearerAuthorization = .init(token: token)
        }
        if response.status != .notFound {
            guard response.status == .ok, (try? response.content.decode(DeletionResult.self).success) == true else {
                throw Abort(.badGateway, reason: "The image could not be deleted. Please try again")
            }
        }
        return response
    }

    private static func configuration() throws -> (endpoint: String, token: String) {
        guard let account = Environment.get("CF_ACCOUNT_ID"), let token = Environment.get("CF_API_KEY") else {
            throw Abort(.serviceUnavailable, reason: "Image storage is temporarily unavailable")
        }
        return ("https://api.cloudflare.com/client/v4/accounts/\(account)/images/v1", token)
    }

    private struct DeletionResult: Decodable {
        let success: Bool
    }

    private struct ResponseBody: Decodable {
        let result: Image
        let success: Bool
    }

    /// The provider ID, filename, access flag, and delivery URLs of an uploaded image.
    struct Image: Decodable {
        let id: String
        let filename: String
        let requireSignedURLs: Bool
        let variants: [URL]

        var publicVariant: URL? {
            variants.first(where: { $0.absoluteString.contains("/public") })
        }

        var thumbnailVariant: URL? {
            variants.first(where: { $0.absoluteString.contains("/thumbnail") })
        }
    }
}
