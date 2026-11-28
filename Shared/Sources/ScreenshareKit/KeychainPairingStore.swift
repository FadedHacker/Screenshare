#if canImport(Security) && canImport(CryptoKit)
import Foundation
import Security

/// Paired devices in the Keychain: one generic-password item per peer (account = its ID, data = JSON
/// with its name and long-term key), plus one item for this device's own ID.
/// On iOS the items are this-device-only and readable after the first unlock.
public final class KeychainPairingStore: PairingStore {
    private let service: String
    private static let selfAccount = "self"

    public init(service: String) {
        self.service = service
    }

    public func localID() -> String {
        if let data = read(account: Self.selfAccount), let id = String(data: data, encoding: .utf8), !id.isEmpty {
            return id
        }
        let id = PairingCrypto.newID()
        write(Data(id.utf8), account: Self.selfAccount)
        return id
    }

    public func peers() -> [PairedPeer] {
        // List the accounts first, then read each one: the macOS file-based keychain rejects
        // kSecReturnData with kSecMatchLimitAll (errSecParam), so one query would find nothing there.
        var query = baseQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item -> PairedPeer? in
            guard let account = item[kSecAttrAccount as String] as? String, account != Self.selfAccount,
                  let data = read(account: account),
                  let peer = try? JSONDecoder().decode(PairedPeer.self, from: data), peer.id == account else { return nil }
            return peer
        }.sorted { $0.name < $1.name }
    }

    public func save(_ peer: PairedPeer) {
        guard peer.id != Self.selfAccount, let data = try? JSONEncoder().encode(peer) else { return }
        write(data, account: peer.id)
    }

    public func remove(id: String) {
        guard id != Self.selfAccount else { return }
        var query = baseQuery()
        query[kSecAttrAccount as String] = id
        SecItemDelete(query as CFDictionary)
    }

    // MARK: -

    private func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }

    private func read(account: String) -> Data? {
        var query = baseQuery()
        query[kSecAttrAccount as String] = account
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func write(_ data: Data, account: String) {
        var query = baseQuery()
        query[kSecAttrAccount as String] = account
        let update = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            query[kSecValueData as String] = data
            #if os(iOS)
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
            SecItemAdd(query as CFDictionary, nil)
        }
    }
}
#endif
