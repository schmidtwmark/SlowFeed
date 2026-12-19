import Foundation
import Security

/// Reads the shared Slowfeed server URL and session token written by the main
/// app into the shared keychain access group.
enum SharedCredentials {
    private static let service = "com.markschmidt.slowfeed-client.shared"
    private static let serverURLAccount = "serverURL"
    private static let sessionIdAccount = "sessionId"

    private static var accessGroup: String? {
        if let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
           !prefix.isEmpty, !prefix.contains("$(") {
            return "\(prefix)com.markschmidt.slowfeed-client"
        }
        return "C2UW47HS8X.com.markschmidt.slowfeed-client"
    }

    static var serverURL: String? {
        read(account: serverURLAccount)
    }

    static var sessionId: String? {
        read(account: sessionIdAccount)
    }

    private static func read(account: String) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }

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
}
