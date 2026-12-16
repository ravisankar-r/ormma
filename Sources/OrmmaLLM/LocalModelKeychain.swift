import Foundation
import Security

/// Stores the optional API key for the local model server in the macOS Keychain. The key is never written to
/// preferences, logs or the index.
public enum LocalModelKeychain {
    private static let service = "app.ormma.mac.local-model-server"
    private static let account = "api-key"

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public static func load() -> String? {
        var q = baseQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Saves the key, or removes it when `key` is nil or empty. Returns false if the Keychain refused.
    @discardableResult
    public static func save(_ key: String?) -> Bool {
        SecItemDelete(baseQuery as CFDictionary)
        guard let key, !key.isEmpty, let data = key.data(using: .utf8) else { return true }
        var q = baseQuery
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}
