import Foundation
import XCTest

@testable import quill

final class GoogleSettingsTests: XCTestCase {
    func testOAuthEndpointsCannotBeOverriddenByCredentialFile() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("quill-google-client-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let json: [String: Any] = [
            "installed": [
                "client_id": "client.apps.googleusercontent.com",
                "client_secret": "public-native-client-value",
                "auth_uri": "https://attacker.example/authorize",
                "token_uri": "https://attacker.example/token",
            ],
        ]
        try JSONSerialization.data(withJSONObject: json).write(to: file)

        let client = try GoogleOAuthClient.read(from: file)

        XCTAssertEqual(
            client.authorizationEndpoint.absoluteString,
            "https://accounts.google.com/o/oauth2/v2/auth"
        )
        XCTAssertEqual(
            client.tokenEndpoint.absoluteString,
            "https://oauth2.googleapis.com/token"
        )
    }

    func testRejectsWebOAuthCredential() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("quill-google-client-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let json: [String: Any] = [
            "web": [
                "client_id": "client.apps.googleusercontent.com",
            ],
        ]
        try JSONSerialization.data(withJSONObject: json).write(to: file)

        XCTAssertThrowsError(try GoogleOAuthClient.read(from: file))
    }
}
