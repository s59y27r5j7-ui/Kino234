import Foundation
import Security

/// 极简 Keychain 封装，按 account 存字符串（115 Cookie、JavDB token 等）。
///
/// 安全取舍：Cookie 等同登录凭据，存 Keychain 比 UserDefaults 安全，
/// 且不会随 App 备份以明文导出。这里用 kSecAttrAccessibleAfterFirstUnlock，
/// 保证后台/锁屏后首次解锁即可读取。
enum KeychainStore {
    private static let service = "com.av115.app"
    static let defaultAccount = "pan115-cookie"

    static func save(_ value: String, account: String = defaultAccount) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func load(account: String = defaultAccount) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String = defaultAccount) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
