import Foundation
import Security

/// Lock-screen passcodes of controlled iPhones, kept in this Mac's login keychain so the host can
/// unlock a phone by itself whenever someone opens it (the phone keeps locking on its own).
enum PasscodeStore {
    private static let service = "MagiControl.iphone-passcode"

    private static func query(_ udid: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: udid]
    }

    static func save(_ code: String, for udid: String) {
        SecItemDelete(query(udid) as CFDictionary)
        var q = query(udid)
        q[kSecValueData as String] = Data(code.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func load(_ udid: String) -> String? {
        var q = query(udid)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(_ udid: String) { SecItemDelete(query(udid) as CFDictionary) }
}
