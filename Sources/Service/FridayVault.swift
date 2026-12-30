import CryptoKit
import Foundation
import LocalAuthentication
import Security

struct FridayCredentials: Codable, Sendable {
    let key: String
    // Persisted field names of the existing login Keychain item.
    // swift-format-ignore: AlwaysUseLowerCamelCase
    let organization_id: String
    // swift-format-ignore: AlwaysUseLowerCamelCase
    let tunnel_id: String
    let storageKey: Data

    func seal(_ data: Data) throws -> Data {
        try AES.GCM.seal(data, using: SymmetricKey(data: storageKey), authenticating: Data("boss-dot.v1".utf8))
            .combined!
    }
    func open(_ data: Data) throws -> Data {
        try AES.GCM.open(
            AES.GCM.SealedBox(combined: data), using: SymmetricKey(data: storageKey),
            authenticating: Data("boss-dot.v1".utf8))
    }
}

// The app's stable signing requirement is the login keychain item's default ACL.
// No shared access group, synchronization, shell, or password command line.
enum FridayVault {
    static let service = "com.local.agentguard.dot.v1"
    struct Failure: Error { let code: OSStatus }
    static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
    static func read(interactive: Bool, account: String = "private") throws -> FridayCredentials? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = !interactive
        context.localizedReason = "使用现有 Friday 连接，同步来信提醒和本人审批"
        q[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(code: status) }
        return try JSONDecoder().decode(FridayCredentials.self, from: data)
    }
}
