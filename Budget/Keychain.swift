import Foundation
import Security

/// Secrets live in iCloud Keychain (synchronizable), so your iPhone and Mac
/// both have them, and they never go into the repo or the shared household.
enum Keychain {
    private static let service = "budget"

    static func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String?, for key: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = base
        add[kSecAttrSynchronizable as String] = true
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }

    // Named keys
    static let plaidClientID = "plaid.clientID"
    static let plaidSecret = "plaid.secret"
    static let plaidEnvironment = "plaid.environment"   // "production" or "sandbox"
    static let plaidItemsCreated = "plaid.itemsCreated" // production logins ever created
    static func plaidToken(_ connectionID: UUID) -> String { "plaid.token.\(connectionID.uuidString)" }
    static func simplefinAccess(_ connectionID: UUID) -> String { "simplefin.access.\(connectionID.uuidString)" }
}
