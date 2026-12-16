import Foundation
import Security

/// Stores the login password used for auto-unlock in the user's login keychain.
enum Keychain {
    private static let service = "dev.personal.ProximityLock"
    private static let account = "mac-login-password"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// Note: after rebuilding the app (new code signature) macOS may ask once
    /// whether ProximityLock may read this item. The app therefore reads it at
    /// launch, while you are at the Mac, and keeps it in memory.
    static var hasPassword: Bool { password() != nil }

    static func password() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func setPassword(_ password: String?) -> Bool {
        SecItemDelete(baseQuery as CFDictionary)
        guard let password, !password.isEmpty else { return true }
        var item = baseQuery
        item[kSecValueData as String] = Data(password.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "ProximityLock unlock password"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
