import CryptoKit
import Foundation
import Security

/// The key as it was kept before the app's identifier was changed. Profiles on disk are
/// sealed with that key, so it is carried over instead of making a new one.
///
/// Only the SHA-256 of a former service name is kept here. The Keychain is asked for the
/// names under which an item with our account name exists, which reads no secret and shows
/// no prompt, and the one whose digest matches is ours.
struct FormerKeychainKey: Sendable {
    static let knownDigests: Set<String> = [
        "e50c39383b8bd76cd9a8c2cfd5164b13998d81253658db0509c1cebab1c3094d"
    ]

    let account: String
    let digests: Set<String>

    func service() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let found = items as? [[String: Any]] else {
            throw SwitcherError.keychain("이전 키 확인 실패 (OSStatus \(status))")
        }
        return found
            .compactMap { $0[kSecAttrService as String] as? String }
            .first { digests.contains(Self.digest(of: $0)) }
    }

    static func digest(of service: String) -> String {
        SHA256.hash(data: Data(service.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
