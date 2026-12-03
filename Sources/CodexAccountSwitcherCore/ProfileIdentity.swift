import Foundation

/// A local identity check prevents cross-account writes; it does not validate tokens.
public enum ProfileIdentity {
    public static func accountID(in data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let id = tokens["account_id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    public static func matches(_ lhs: ProfileSecret, _ rhs: ProfileSecret) -> Bool {
        guard let left = lhs.accountEmail, let right = rhs.accountEmail,
              left.caseInsensitiveCompare(right) == .orderedSame else { return false }
        let a = accountID(in: lhs.authCache)
        let b = accountID(in: rhs.authCache)
        // Two legacy caches can fall back to email; losing a known ID is unsafe.
        return a == b
    }
}
