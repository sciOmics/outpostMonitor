// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Security

/// SNMP details live in the login keychain, never in hosts.json.
enum Keychain {
    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Outpost SNMP", kSecAttrAccount: account]
    }
    static func load(_ account: String) -> SNMPCredentials? {
        var q = query(account), out: CFTypeRef?
        q[kSecReturnData] = true
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(SNMPCredentials.self, from: d)
    }
    static func delete(_ account: String) { SecItemDelete(query(account) as CFDictionary) }
    static func save(_ c: SNMPCredentials, _ account: String) -> String? {
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData] = try? JSONEncoder().encode(c)
        let r = SecItemAdd(q as CFDictionary, nil)
        return r == errSecSuccess ? nil : (SecCopyErrorMessageString(r, nil) as String? ?? "Keychain error \(r)")
    }
}
