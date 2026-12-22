import Foundation
import Security

/// One generic password in the login Keychain.
struct KeychainPassword: Sendable {
    let service: String
    let account: String

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func read() -> Data? {
        var match = query
        match[kSecReturnData as String] = true
        match[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(match as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    /// False when the Keychain refused the write.
    @discardableResult
    func save(_ data: Data) -> Bool {
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated == errSecSuccess }
        var item = query
        item[kSecValueData as String] = data
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func delete() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// The user's OpenAI key for online interpretation.
enum OpenAIKey {
    private static let item = KeychainPassword(service: "MimiVox OpenAI API key", account: "openai")

    static func read() -> String? {
        item.read().flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func save(_ key: String) -> Bool { item.save(Data(key.utf8)) }
    static func delete() -> Bool { item.delete() }
}
