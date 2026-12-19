import Foundation
import Vapor

private let allowedOrigins: Set<String> = [
    "http://127.0.0.1:5173",
    "http://localhost:5173",
    "http://localhost:5002",
    "https://upload.radiancewallpapers.com",
    "https://beta.upload.radiancewallpapers.com",
    "https://radiancewallpapers.com",
    "https://app.radiancewallpapers.com",
]

private func isOriginAllowed(_ origin: String) -> Bool {
    if allowedOrigins.contains(origin) { return true }
    if origin.hasSuffix(".8927man.workers.dev") && origin.hasPrefix("https://") { return true }
    return false
}

struct DynamicCORSMiddleware: AsyncMiddleware {
    private let allowedMethods: String = "GET, POST, PUT, OPTIONS, DELETE, PATCH"
    private let allowedHeaders: String = "Accept, Authorization, Content-Type, Origin, X-Requested-With, User-Agent, Access-Control-Allow-Origin"

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let origin = request.headers.first(name: .origin) ?? ""
        let resolvedOrigin = isOriginAllowed(origin) ? origin : ""

        if request.method == .OPTIONS {
            let response = Response(status: .noContent)
            response.headers.replaceOrAdd(name: .accessControlAllowOrigin, value: resolvedOrigin)
            response.headers.replaceOrAdd(name: .accessControlAllowMethods, value: allowedMethods)
            response.headers.replaceOrAdd(name: .accessControlAllowHeaders, value: allowedHeaders)
            response.headers.replaceOrAdd(name: .accessControlAllowCredentials, value: "true")
            response.headers.replaceOrAdd(name: .accessControlMaxAge, value: "600")
            return response
        }

        let response = try await next.respond(to: request)
        response.headers.replaceOrAdd(name: .accessControlAllowOrigin, value: resolvedOrigin)
        response.headers.replaceOrAdd(name: .accessControlAllowMethods, value: allowedMethods)
        response.headers.replaceOrAdd(name: .accessControlAllowHeaders, value: allowedHeaders)
        response.headers.replaceOrAdd(name: .accessControlAllowCredentials, value: "true")
        return response
    }
}
