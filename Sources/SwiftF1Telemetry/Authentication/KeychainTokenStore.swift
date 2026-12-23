import Foundation
import Crypto
#if canImport(Security)
import Security
#endif

protocol TokenStore: Sendable {
    func read() throws -> String?
    func save(_ value: String) throws
    func remove() throws
}

struct KeychainTokenStore: TokenStore {
    let username: String
    #if canImport(Security)
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "SwiftF1Telemetry.F1TV.subscription",
            kSecAttrAccount as String: Data(SHA256.hash(data: Data(username.utf8))).base64EncodedString(),
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    func read() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data else {
            throw F1AuthenticationError.storageFailed
        }
        return String(data: bytes, encoding: .utf8)
    }

    func save(_ value: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw F1AuthenticationError.storageFailed }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw F1AuthenticationError.storageFailed
        }
    }
    #else
    // Do not fall back to a plain-text file on platforms without Keychain.
    func read() -> String? { nil }
    func save(_ value: String) {}
    func remove() {}
    #endif
}
