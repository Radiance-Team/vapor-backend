import Crypto
import JWTKit
import Vapor

/// Local signing keys and a matching JWKS response, without contacting a Clerk tenant.
struct TestClerkSigner: Sendable {
    let jwks: Data
    let keys: JWTKeyCollection

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func make() async throws -> Self {
        let privateKey = P384.Signing.PrivateKey()
        let bytes = privateKey.publicKey.x963Representation
        let jwks = try JSONSerialization.data(withJSONObject: ["keys": [[
            "kty": "EC", "alg": "ES384", "crv": "P-384", "kid": "test",
            "x": base64URL(Data(bytes[1..<49])),
            "y": base64URL(Data(bytes[49..<97]))
        ]]])
        let signer = try ES384PrivateKey(key: base64URL(privateKey.rawRepresentation))
        let keys = await JWTKeyCollection().add(ecdsa: signer, kid: "test")
        return .init(jwks: jwks, keys: keys)
    }
}
