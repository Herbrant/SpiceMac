import Foundation
import Security

/// Passwords of the saved connections.
enum Keychain {
    private static let service = "io.github.herbrant.MetalSpice"

    private static func query(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString]
    }

    static func password(for id: UUID) -> String? {
        var query = query(id)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Saves the password, or removes it when it is empty. Returns false on failure.
    @discardableResult
    static func setPassword(_ password: String?, for id: UUID, name: String) -> Bool {
        guard let password, !password.isEmpty else {
            let status = SecItemDelete(query(id) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let values: [CFString: Any] = [
            kSecValueData: Data(password.utf8), kSecAttrLabel: "MetalSpice: \(name)",
        ]
        let status = SecItemUpdate(query(id) as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        return SecItemAdd(query(id).merging(values) { $1 } as CFDictionary, nil) == errSecSuccess
    }
}
