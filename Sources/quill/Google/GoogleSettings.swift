import Foundation

struct GoogleIntegrationSettings: Equatable, Sendable {
    let enabled: Bool
    let oauthClientFile: URL
    let calendarID: String
    let includeEventDescription: Bool

    /// Deliberately narrow scopes:
    /// - drive.file: documents Quill creates, not the user's whole Drive
    /// - calendar.events.owned.readonly: read-only events owned by the user
    static let scopes = [
        "https://www.googleapis.com/auth/drive.file",
        "https://www.googleapis.com/auth/calendar.events.owned.readonly",
    ]
}

struct GoogleOAuthClient: Sendable {
    let clientID: String
    let clientSecret: String?
    let authorizationEndpoint: URL
    let tokenEndpoint: URL

    enum ClientError: Error, CustomStringConvertible {
        case unreadable(URL)
        case invalid(URL)
        case wrongApplicationType(URL)

        var description: String {
            switch self {
            case .unreadable(let url):
                return "can't read Google OAuth client file at \(url.path)"
            case .invalid(let url):
                return "invalid Google OAuth client file at \(url.path)"
            case .wrongApplicationType(let url):
                return "Google OAuth client at \(url.path) must be a Desktop app credential"
            }
        }
    }

    static func read(from url: URL) throws -> GoogleOAuthClient {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ClientError.unreadable(url)
        }
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw ClientError.invalid(url)
        }
        guard let installed = root["installed"] as? [String: Any] else {
            throw ClientError.wrongApplicationType(url)
        }
        guard
            let clientID = installed["client_id"] as? String,
            !clientID.isEmpty
        else {
            throw ClientError.invalid(url)
        }
        return GoogleOAuthClient(
            clientID: clientID,
            clientSecret: installed["client_secret"] as? String,
            // Do not trust endpoint overrides from the downloaded JSON. OAuth
            // codes and refresh tokens may only go to Google's fixed hosts.
            authorizationEndpoint: URL(
                string: "https://accounts.google.com/o/oauth2/v2/auth"
            )!,
            tokenEndpoint: URL(string: "https://oauth2.googleapis.com/token")!
        )
    }
}
