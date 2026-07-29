import Foundation
import Security

struct GoogleOAuthTokens: Codable, Equatable, Sendable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date
    let scope: String?
    let tokenType: String

    var hasUsableRefreshToken: Bool {
        guard let refreshToken else { return false }
        return !refreshToken.isEmpty
    }

    func isAccessTokenValid(at date: Date = Date()) -> Bool {
        !accessToken.isEmpty && expiresAt.timeIntervalSince(date) > 60
    }
}

enum GoogleTokenStore {
    private static let service = "com.digimata.quill.google-oauth"

    enum StoreError: Error, CustomStringConvertible {
        case unexpectedStatus(OSStatus)
        case invalidData

        var description: String {
            switch self {
            case .unexpectedStatus(let status):
                let message = SecCopyErrorMessageString(status, nil) as String?
                return "macOS Keychain error \(status): \(message ?? "unknown")"
            case .invalidData:
                return "Google OAuth token in macOS Keychain is unreadable"
            }
        }
    }

    static func load(clientID: String) throws -> GoogleOAuthTokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: clientID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw StoreError.unexpectedStatus(status)
        }
        guard
            let data = item as? Data,
            let tokens = try? JSONDecoder().decode(GoogleOAuthTokens.self, from: data)
        else {
            throw StoreError.invalidData
        }
        return tokens
    }

    static func save(_ tokens: GoogleOAuthTokens, clientID: String) throws {
        let data = try JSONEncoder().encode(tokens)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: clientID,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            attributes as CFDictionary
        )
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw StoreError.unexpectedStatus(updateStatus)
        }

        var add = query
        for (key, value) in attributes {
            add[key] = value
        }
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw StoreError.unexpectedStatus(addStatus)
        }
    }

    static func delete(clientID: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: clientID,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StoreError.unexpectedStatus(status)
        }
    }
}
