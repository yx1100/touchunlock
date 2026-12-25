import Foundation
import Security

/// 登录钥匙串里各枚指纹独立绑定的密码（仅用于未锁屏时向桌面密码框输入）。
/// 不联网、不同步 iCloud（kSecAttrSynchronizable = false）；钥匙串项的访问控制绑定本应用的代码签名。
/// 锁屏解锁密码不保存在本机钥匙串中，仅按需写入硬件设备。
enum PasswordStore {
    static let service = "local.touchunlock.password"

    private static func fingerprintAccount(_ id: Int) -> String { "fp:\(id)" }

    enum StoreError: Error { case keychain(OSStatus) }

    private static func query(forFingerprint id: Int) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: fingerprintAccount(id),
         kSecAttrSynchronizable as String: false]
    }

    private static func attributes(_ data: Data) -> [String: Any] {
        [kSecValueData as String: data,
         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
    }

    static func save(_ password: String, forFingerprint id: Int) throws {
        let attributes = attributes(Data(password.utf8))
        let status = SecItemUpdate(query(forFingerprint: id) as CFDictionary, attributes as CFDictionary)
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound:
            var item = query(forFingerprint: id)
            item.merge(attributes) { _, new in new }
            let added = SecItemAdd(item as CFDictionary, nil)
            if added != errSecSuccess { throw StoreError.keychain(added) }
        default: throw StoreError.keychain(status)
        }
    }

    static func load(forFingerprint id: Int) -> String? {
        var q = query(forFingerprint: id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func exists(forFingerprint id: Int) -> Bool {
        var q = query(forFingerprint: id)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    static func delete(forFingerprint id: Int) {
        SecItemDelete(query(forFingerprint: id) as CFDictionary)
    }
}
