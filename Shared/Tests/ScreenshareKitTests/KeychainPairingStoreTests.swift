#if canImport(Security) && canImport(CryptoKit)
import Security
import XCTest
@testable import ScreenshareKit

/// Uses the real Keychain (the login keychain on macOS) under a throwaway service name.
final class KeychainPairingStoreTests: XCTestCase {
    private var service = ""

    override func setUp() {
        service = "com.example.screenshare.tests.\(UUID().uuidString)"
    }

    override func tearDown() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }

    /// A saved peer has to come back from `peers()`: on macOS a single "all items with data" query
    /// fails, which left the Mac unable to see any phone it had paired with.
    func testSavedPeersAreListed() {
        let store = KeychainPairingStore(service: service)
        let selfID = store.localID()
        let a = PairedPeer(id: PairingCrypto.newID(), name: "Alpha", key: PairingCrypto.newKey())
        let b = PairedPeer(id: PairingCrypto.newID(), name: "Beta", key: PairingCrypto.newKey())
        store.save(b)
        store.save(a)

        XCTAssertEqual(store.peers(), [a, b])
        XCTAssertEqual(store.peer(id: b.id), b)
        XCTAssertEqual(store.localID(), selfID, "the device's own ID is kept and never listed as a peer")

        var renamed = a
        renamed.name = "Alpha 2"
        store.save(renamed)
        XCTAssertEqual(store.peers(), [renamed, b])

        store.remove(id: a.id)
        XCTAssertEqual(store.peers(), [b])
    }
}
#endif
