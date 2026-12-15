import Foundation
import Security

// UI needs only presence and mutation. Never load an existing secret into a view.
protocol ProviderKeys {
    func contains(_ provider: Provider) -> Bool
    func write(_ key: String, for provider: Provider) -> Bool
    func remove(_ provider: Provider) -> Bool
}

struct KeychainKeys: ProviderKeys {
    let service: String
    init(service: String = "org.freedive.setup-demo.provider") { self.service = service }

    private func query(_ provider: Provider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: provider.rawValue,
         kSecAttrSynchronizable as String: false]
    }

    func contains(_ provider: Provider) -> Bool {
        SecItemCopyMatching(query(provider) as CFDictionary, nil) == errSecSuccess
    }

    func write(_ key: String, for provider: Provider) -> Bool {
        var item = query(provider)
        let data = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(item as CFDictionary, data as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        item.merge(data) { _, value in value }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    func remove(_ provider: Provider) -> Bool {
        let status = SecItemDelete(query(provider) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// Disposable storage only for tests and screenshots.
final class MemoryKeys: ProviderKeys {
    var values: [Provider: String] = [:]
    var fail = false
    func contains(_ provider: Provider) -> Bool { values[provider] != nil }
    func write(_ key: String, for provider: Provider) -> Bool {
        guard !fail else { return false }
        values[provider] = key
        return true
    }
    func remove(_ provider: Provider) -> Bool {
        guard !fail else { return false }
        values.removeValue(forKey: provider)
        return true
    }
}
