@testable import VaporBackend
import Testing
import Vapor

extension V1ReplicationTests {
    @Test("Service-account JSON loads from the environment with PEM newlines and destination overrides")
    func environmentCredentials() throws {
        let names = ["FIREBASE_SERVICE_ACCOUNT_JSON", "FIREBASE_PROJECT_ID", "FIREBASE_DATABASE_ID"]
        let previous = names.map { Environment.get($0) }
        defer {
            for (name, value) in zip(names, previous) {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        }
        for name in names { unsetenv(name) }
        #expect(throws: (any Error).self) { try FirebaseTransportConfiguration.fromEnvironment() }
        let pem = "-----BEGIN PRIVATE KEY-----\nfixture\n-----END PRIVATE KEY-----\n"
        let data = try JSONEncoder().encode([
            "project_id": "fixture-project", "client_email": "fixture@example.com", "private_key": pem
        ])
        setenv("FIREBASE_SERVICE_ACCOUNT_JSON", String(decoding: data, as: UTF8.self), 1)
        let configuration = try FirebaseTransportConfiguration.fromEnvironment()
        #expect(configuration.projectID == "fixture-project")
        #expect(configuration.databaseID == "(default)")
        #expect(configuration.clientEmail == "fixture@example.com")
        #expect(configuration.privateKey == pem)
        setenv("FIREBASE_PROJECT_ID", "", 1)
        setenv("FIREBASE_DATABASE_ID", "", 1)
        let emptyOverrides = try FirebaseTransportConfiguration.fromEnvironment()
        #expect(emptyOverrides.projectID == "fixture-project")
        #expect(emptyOverrides.databaseID == "(default)")
        setenv("FIREBASE_PROJECT_ID", "override-project", 1)
        setenv("FIREBASE_DATABASE_ID", "replica", 1)
        let overridden = try FirebaseTransportConfiguration.fromEnvironment()
        #expect(overridden.projectID == "override-project")
        #expect(overridden.databaseID == "replica")
        for invalid in ["", "/tmp/service-account.json", "{malformed}"] {
            setenv("FIREBASE_SERVICE_ACCOUNT_JSON", invalid, 1)
            #expect(throws: (any Error).self) { try FirebaseTransportConfiguration.fromEnvironment() }
        }
    }
}
