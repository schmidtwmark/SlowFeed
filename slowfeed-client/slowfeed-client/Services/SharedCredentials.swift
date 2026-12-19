import Foundation
import Security

/// Keychain-backed store shared between the main Slowfeed app and the
/// Share Extension via the `$(AppIdentifierPrefix)com.markschmidt.slowfeed-client`
/// keychain access group (already granted by both targets' entitlements and
/// provisioning profiles, without needing a separate App Group container).
enum SharedCredentials {
    private static let service = "com.markschmidt.slowfeed-client.shared"
    private static let serverURLAccount = "serverURL"
    private static let sessionIdAccount = "sessionId"

    /// Full keychain access group including the team prefix injected via
    /// Info.plist (`AppIdentifierPrefix = $(AppIdentifierPrefix)`).
    private static var accessGroup: String? {
        if let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
           !prefix.isEmpty, !prefix.contains("$(") {
            return "\(prefix)com.markschmidt.slowfeed-client"
        }
        return "C2UW47HS8X.com.markschmidt.slowfeed-client"
    }

    static var serverURL: String? {
        get { read(account: serverURLAccount) }
        set { write(newValue, account: serverURLAccount) }
    }

    static var sessionId: String? {
        get { read(account: sessionIdAccount) }
        set { write(newValue, account: sessionIdAccount) }
    }

    private static func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    private static func read(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func write(_ value: String?, account: String) {
        let query = baseQuery(account: account)
        SecItemDelete(query as CFDictionary)

        guard let value, !value.isEmpty, let data = value.data(using: .utf8) else {
            return
        }

        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}
