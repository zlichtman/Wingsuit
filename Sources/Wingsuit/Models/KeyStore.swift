import Foundation
import Security

/// API keys, kept in the Mac's Keychain and nowhere else. A key is never logged, never written
/// to a file, and never shown again after it is typed.
enum KeyStore {
    private static let service = "com.zlichtman.wingsuit.keys"

    static func key(for provider: ProviderKind) -> String? {
        read(base(provider))
    }

    /// Separate from chat keys, including when both services are from the same vendor.
    static func speechKey(account: String) -> String? { read(speech(account)) }

    static func saveSpeechKey(_ key: String, account: String) -> Bool {
        save(key, base: speech(account), label: "Wingsuit spoken replies")
    }

    static func removeSpeechKey(account: String) -> Bool {
        let status = SecItemDelete(speech(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func speech(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service + ".speech",
         kSecAttrAccount as String: account]
    }

    private static func read(_ attributes: [String: Any]) -> String? {
        var query = attributes
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func set(_ key: String, for provider: ProviderKind) -> Bool {
        save(key, base: base(provider), label: "Wingsuit: \(provider.name) key")
    }

    private static func save(_ key: String, base: [String: Any], label: String) -> Bool {
        let data = Data(key.utf8)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel as String] = label
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove(_ provider: ProviderKind) {
        SecItemDelete(base(provider) as CFDictionary)
    }

    private static func base(_ provider: ProviderKind) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
        ]
    }
}
