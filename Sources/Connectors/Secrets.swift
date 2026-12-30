import Foundation
import Security

enum Vault {
    #if HUB_TEST
        private static let service = hubBundleID + ".tests." + UUID().uuidString
    #else
        private static let service = hubBundleID + ".connectors"
    #endif
    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw Issue.message("无法生成本机令牌。")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    private static func base(_ id: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id,
            kSecAttrSynchronizable: false,
        ]
    }
    static func store(_ value: String, kind: String) throws -> String {
        guard !value.clean.isEmpty else { throw Issue.message("请输入有效值。") }
        let id = kind + "-" + UUID().uuidString
        var q = base(id)
        q[kSecAttrLabel] = "Mac 事件中心 · " + kind
        q[kSecValueData] = Data(value.utf8)
        q[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let rc = SecItemAdd(q as CFDictionary, nil)
        guard rc == errSecSuccess else { throw Issue.message("钥匙串未保存（\(rc)）。") }
        return id
    }
    static func read(_ id: String) throws -> String {
        guard !id.isEmpty else { throw Issue.message("连接未设置。") }
        var q = base(id)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let rc = SecItemCopyMatching(q as CFDictionary, &result)
        guard rc == errSecSuccess, let data = result as? Data, let s = String(data: data, encoding: .utf8),
            !s.isEmpty
        else {
            throw Issue.message("无法读取连接的钥匙串项目（\(rc)），请在连接器中重新设置。")
        }
        return s
    }
    static func remove(_ id: String) throws {
        if id.isEmpty { return }
        let rc = SecItemDelete(base(id) as CFDictionary)
        guard rc == errSecSuccess || rc == errSecItemNotFound else {
            throw Issue.message("旧钥匙串项目未移除，请检查钥匙串（\(rc)）。")
        }
    }
}
