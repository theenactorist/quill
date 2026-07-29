import AppKit
import CryptoKit
import Foundation
import Security

enum GoogleIntegrationError: Error, CustomStringConvertible {
    case disabled
    case notAuthorized
    case browserLaunchFailed
    case authorizationDenied(String)
    case stateMismatch
    case invalidResponse(String)
    case http(status: Int, message: String)

    var description: String {
        switch self {
        case .disabled:
            return "Google integration is disabled in config"
        case .notAuthorized:
            return "Google is not authorized; run `quill google auth`"
        case .browserLaunchFailed:
            return "couldn't open the system browser for Google authorization"
        case .authorizationDenied(let reason):
            return "Google authorization was denied (\(reason))"
        case .stateMismatch:
            return "Google OAuth state did not match; authorization was rejected"
        case .invalidResponse(let context):
            return "invalid response from Google (\(context))"
        case .http(let status, let message):
            return "Google API returned HTTP \(status)\(message.isEmpty ? "" : ": \(message)")"
        }
    }
}

actor GoogleOAuthManager {
    private let settings: GoogleIntegrationSettings
    private let urlSession: URLSession

    init(
        settings: GoogleIntegrationSettings,
        urlSession: URLSession = .shared
    ) {
        self.settings = settings
        self.urlSession = urlSession
    }

    func isAuthorized() throws -> Bool {
        let client = try GoogleOAuthClient.read(from: settings.oauthClientFile)
        guard let tokens = try GoogleTokenStore.load(clientID: client.clientID) else {
            return false
        }
        return tokens.isAccessTokenValid() || tokens.hasUsableRefreshToken
    }

    func authorizeInteractively() async throws {
        let client = try GoogleOAuthClient.read(from: settings.oauthClientFile)
        let callbackServer = try OAuthCallbackServer()
        let port = try await callbackServer.start()
        let redirectURI = "http://127.0.0.1:\(port)"
        let state = try Self.randomURLSafe(byteCount: 24)
        let verifier = try Self.randomURLSafe(byteCount: 64)
        let challenge = Self.base64URL(
            Data(SHA256.hash(data: Data(verifier.utf8)))
        )

        guard var components = URLComponents(
            url: client.authorizationEndpoint,
            resolvingAgainstBaseURL: false
        ) else {
            throw GoogleIntegrationError.invalidResponse("authorization endpoint")
        }
        components.queryItems = [
            URLQueryItem(name: "client_id", value: client.clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: GoogleIntegrationSettings.scopes.joined(separator: " ")),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "include_granted_scopes", value: "true"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        guard let authorizationURL = components.url else {
            throw GoogleIntegrationError.invalidResponse("authorization URL")
        }

        let opened = await MainActor.run {
            NSWorkspace.shared.open(authorizationURL)
        }
        guard opened else {
            callbackServer.cancel()
            throw GoogleIntegrationError.browserLaunchFailed
        }

        let callback = try await callbackServer.waitForCallback()
        if let error = callback.error {
            throw GoogleIntegrationError.authorizationDenied(error)
        }
        guard callback.state == state else {
            throw GoogleIntegrationError.stateMismatch
        }
        guard let code = callback.code, !code.isEmpty else {
            throw GoogleIntegrationError.invalidResponse("authorization code")
        }

        let response: TokenResponse = try await postTokenForm(
            [
                "client_id": client.clientID,
                "client_secret": client.clientSecret,
                "code": code,
                "code_verifier": verifier,
                "grant_type": "authorization_code",
                "redirect_uri": redirectURI,
            ],
            client: client
        )
        guard let refreshToken = response.refreshToken, !refreshToken.isEmpty else {
            throw GoogleIntegrationError.invalidResponse("missing refresh token")
        }
        try GoogleTokenStore.save(
            response.tokens(refreshToken: refreshToken),
            clientID: client.clientID
        )
    }

    func logout() throws {
        let client = try GoogleOAuthClient.read(from: settings.oauthClientFile)
        try GoogleTokenStore.delete(clientID: client.clientID)
    }

    func authorizedData(for request: URLRequest) async throws -> Data {
        var request = request
        let initial = try await accessToken()
        request.setValue("Bearer \(initial)", forHTTPHeaderField: "Authorization")
        var (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GoogleIntegrationError.invalidResponse("non-HTTP response")
        }
        if http.statusCode == 401 {
            let refreshed = try await refreshAccessToken(force: true)
            request.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
            (data, response) = try await urlSession.data(for: request)
        }
        try Self.validate(data: data, response: response)
        return data
    }

    private func accessToken() async throws -> String {
        let client = try GoogleOAuthClient.read(from: settings.oauthClientFile)
        guard let tokens = try GoogleTokenStore.load(clientID: client.clientID) else {
            throw GoogleIntegrationError.notAuthorized
        }
        if tokens.isAccessTokenValid() {
            return tokens.accessToken
        }
        return try await refresh(tokens: tokens, client: client)
    }

    private func refreshAccessToken(force: Bool) async throws -> String {
        let client = try GoogleOAuthClient.read(from: settings.oauthClientFile)
        guard let tokens = try GoogleTokenStore.load(clientID: client.clientID) else {
            throw GoogleIntegrationError.notAuthorized
        }
        if !force, tokens.isAccessTokenValid() {
            return tokens.accessToken
        }
        return try await refresh(tokens: tokens, client: client)
    }

    private func refresh(
        tokens: GoogleOAuthTokens,
        client: GoogleOAuthClient
    ) async throws -> String {
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else {
            throw GoogleIntegrationError.notAuthorized
        }
        let response: TokenResponse = try await postTokenForm(
            [
                "client_id": client.clientID,
                "client_secret": client.clientSecret,
                "refresh_token": refreshToken,
                "grant_type": "refresh_token",
            ],
            client: client
        )
        let updated = response.tokens(refreshToken: response.refreshToken ?? refreshToken)
        try GoogleTokenStore.save(updated, clientID: client.clientID)
        return updated.accessToken
    }

    private func postTokenForm<T: Decodable>(
        _ fields: [String: String?],
        client: GoogleOAuthClient
    ) async throws -> T {
        var form = URLComponents()
        form.queryItems = fields.compactMap { key, value in
            value.map { URLQueryItem(name: key, value: $0) }
        }
        var request = URLRequest(url: client.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue(
            "application/x-www-form-urlencoded",
            forHTTPHeaderField: "Content-Type"
        )
        request.httpBody = Data((form.percentEncodedQuery ?? "").utf8)
        let (data, response) = try await urlSession.data(for: request)
        try Self.validate(data: data, response: response)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GoogleIntegrationError.invalidResponse("OAuth token JSON")
        }
    }

    private static func validate(data: Data, response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw GoogleIntegrationError.invalidResponse("non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = googleErrorMessage(data) ?? ""
            throw GoogleIntegrationError.http(status: http.statusCode, message: message)
        }
    }

    private static func googleErrorMessage(_ data: Data) -> String? {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let error = json["error"] as? [String: Any] {
            return error["message"] as? String
                ?? error["status"] as? String
        }
        if let error = json["error"] as? String {
            return error
        }
        return nil
    }

    private static func randomURLSafe(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw GoogleIntegrationError.invalidResponse("secure random generator")
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private struct TokenResponse: Decodable {
    let accessToken: String
    let expiresIn: TimeInterval
    let refreshToken: String?
    let scope: String?
    let tokenType: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
        case tokenType = "token_type"
    }

    func tokens(refreshToken: String) -> GoogleOAuthTokens {
        GoogleOAuthTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(expiresIn),
            scope: scope,
            tokenType: tokenType ?? "Bearer"
        )
    }
}
