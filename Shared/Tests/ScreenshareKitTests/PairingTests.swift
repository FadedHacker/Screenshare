import XCTest
@testable import ScreenshareKit

/// Deterministic generator for tests (SplitMix64).
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class PairingCodeTests: XCTestCase {
    func testRandomCodesAreSixDigitsWithLeadingZeros() {
        var rng = SeededGenerator(state: 1)
        let codes = (0..<2000).map { _ in PairingCode.random(using: &rng) }
        XCTAssertTrue(codes.allSatisfy { $0.count == 6 && PairingCode.normalize($0) == $0 })
        XCTAssertTrue(codes.contains { $0.hasPrefix("0") }, "codes below 100000 keep their leading zeros")
        XCTAssertGreaterThan(Set(codes).count, 1990)
    }

    func testNormalize() {
        XCTAssertEqual(PairingCode.normalize("123 456"), "123456")
        XCTAssertEqual(PairingCode.normalize(" 012-345 "), "012345")
        XCTAssertNil(PairingCode.normalize("12345"))
        XCTAssertNil(PairingCode.normalize("1234567"))
        XCTAssertNil(PairingCode.normalize("12a456"))
        XCTAssertNil(PairingCode.normalize("١٢٣٤٥٦"), "only ASCII digits")
        XCTAssertEqual(PairingCode.display("012345"), "012 345")
    }
}

final class PairingCryptoTests: XCTestCase {
    let salt = Data(repeating: 1, count: 16)

    func testPairingKeyIsDeterministicAndBoundToEveryInput() {
        let key = PairingCrypto.pairingKey(code: "123456", salt: salt, phoneID: "phone")
        XCTAssertEqual(key.count, 32)
        XCTAssertEqual(key, PairingCrypto.pairingKey(code: "123456", salt: salt, phoneID: "phone"))
        XCTAssertNotEqual(key, PairingCrypto.pairingKey(code: "123457", salt: salt, phoneID: "phone"))
        XCTAssertNotEqual(key, PairingCrypto.pairingKey(code: "123456", salt: Data(repeating: 2, count: 16), phoneID: "phone"))
        XCTAssertNotEqual(key, PairingCrypto.pairingKey(code: "123456", salt: salt, phoneID: "other"))
        XCTAssertNil(key.range(of: Data("123456".utf8)), "the code must not show up in the key")
    }

    func testProofOnlyVerifiesWithSameKeyConnectionAndMac() {
        let key = PairingCrypto.newKey()
        let exporter = PairingCrypto.randomBytes(32)
        let proof = PairingCrypto.proof(key: key, exporter: exporter, macID: "mac")
        XCTAssertTrue(PairingCrypto.verify(proof, key: key, exporter: exporter, macID: "mac"))
        XCTAssertFalse(PairingCrypto.verify(proof, key: PairingCrypto.newKey(), exporter: exporter, macID: "mac"))
        XCTAssertFalse(PairingCrypto.verify(proof, key: key, exporter: PairingCrypto.randomBytes(32), macID: "mac"),
                       "a proof from another connection is useless")
        XCTAssertFalse(PairingCrypto.verify(proof, key: key, exporter: exporter, macID: "mac2"))
        XCTAssertFalse(PairingCrypto.verify(Data(), key: key, exporter: exporter, macID: "mac"))
    }

    func testIDsAndHex() {
        let id = PairingCrypto.newID()
        XCTAssertEqual(id.count, 32)
        XCTAssertNotEqual(id, PairingCrypto.newID())
        XCTAssertEqual(Hex.decode(Hex.encode(Data([0, 1, 0xab, 0xff]))), Data([0, 1, 0xab, 0xff]))
        XCTAssertNil(Hex.decode("abc"))
        XCTAssertNil(Hex.decode("zz"))
    }
}

final class PairingRateLimiterTests: XCTestCase {
    func testLockoutAfterThreeWrongCodesThenDoubles() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var limiter = PairingRateLimiter(attemptsPerCode: 3, initialLockout: 30, maximumLockout: 100)
        XCTAssertFalse(limiter.recordFailure(now: t0))
        XCTAssertFalse(limiter.recordFailure(now: t0))
        XCTAssertTrue(limiter.recordFailure(now: t0))
        XCTAssertTrue(limiter.isLockedOut(now: t0.addingTimeInterval(29)))
        XCTAssertEqual(limiter.remaining(now: t0.addingTimeInterval(10)), 20)
        XCTAssertTrue(limiter.recordFailure(now: t0.addingTimeInterval(10)), "tries during a lockout don't count down")
        XCTAssertFalse(limiter.isLockedOut(now: t0.addingTimeInterval(30)))

        let t1 = t0.addingTimeInterval(30)
        limiter.recordFailure(now: t1)
        limiter.recordFailure(now: t1)
        XCTAssertTrue(limiter.recordFailure(now: t1))
        XCTAssertEqual(limiter.remaining(now: t1), 60)

        let t2 = t1.addingTimeInterval(60)
        for _ in 0..<3 { limiter.recordFailure(now: t2) }
        XCTAssertEqual(limiter.remaining(now: t2), 100, "capped")

        limiter.reset()
        XCTAssertFalse(limiter.isLockedOut(now: t2))
        XCTAssertFalse(limiter.recordFailure(now: t2))
    }
}

final class PairingWindowTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1000)

    func testOpenKeepsCodeUntilItExpires() throws {
        var rng = SeededGenerator(state: 7)
        var window = PairingWindow()
        XCTAssertTrue(window.open(now: t0, using: &rng))
        let offer = try XCTUnwrap(window.offer)
        XCTAssertEqual(offer.salt.count, 16)
        XCTAssertFalse(window.open(now: t0.addingTimeInterval(10), using: &rng), "same code while it's valid")
        XCTAssertEqual(window.offer, offer)
        XCTAssertEqual(window.nextDeadline, t0.addingTimeInterval(PairingWindow.lifetime))

        XCTAssertTrue(window.tick(now: offer.expires, wanted: true, using: &rng))
        let next = try XCTUnwrap(window.offer)
        XCTAssertNotEqual(next.salt, offer.salt, "an expired code is replaced")

        XCTAssertTrue(window.tick(now: next.expires, wanted: false, using: &rng))
        XCTAssertEqual(window.state, .closed)
    }

    func testWrongCodesDropTheCodeAndLockOut() throws {
        var rng = SeededGenerator(state: 9)
        var window = PairingWindow()
        window.open(now: t0, using: &rng)
        let first = try XCTUnwrap(window.offer)
        XCTAssertFalse(window.wrongCode(now: t0))
        XCTAssertFalse(window.wrongCode(now: t0))
        XCTAssertEqual(window.offer, first, "a couple of typos keep the code")
        XCTAssertTrue(window.wrongCode(now: t0))
        XCTAssertEqual(window.state, .lockedOut(until: t0.addingTimeInterval(30)))
        XCTAssertNil(window.offer)

        // Reopening or closing during the lockout doesn't get around it.
        XCTAssertFalse(window.open(now: t0.addingTimeInterval(5), using: &rng))
        XCTAssertFalse(window.close())
        XCTAssertFalse(window.tick(now: t0.addingTimeInterval(29), wanted: true, using: &rng))

        XCTAssertTrue(window.tick(now: t0.addingTimeInterval(30), wanted: true, using: &rng))
        let second = try XCTUnwrap(window.offer)
        XCTAssertNotEqual(second.salt, first.salt, "after a lockout there's a new code")
    }

    func testPairingClosesAndResetsTheCount() {
        var rng = SeededGenerator(state: 3)
        var window = PairingWindow()
        window.open(now: t0, using: &rng)
        window.wrongCode(now: t0)
        window.wrongCode(now: t0)
        window.paired()
        XCTAssertEqual(window.state, .closed)
        XCTAssertEqual(window.limiter.failures, 0)
        XCTAssertFalse(window.wrongCode(now: t0), "a closed window ignores handshake failures")
    }

    func testCloseWhenNotWanted() {
        var window = PairingWindow()
        window.open(now: t0)
        XCTAssertTrue(window.close())
        XCTAssertFalse(window.tick(now: t0, wanted: false))
        XCTAssertEqual(window.state, .closed)
    }
}

final class PhoneAdvertTests: XCTestCase {
    func testRoundTrip() {
        let salt = Data(repeating: 0xab, count: 16)
        let advert = PhoneAdvert(phoneID: "abc123", pairingSalt: salt)
        XCTAssertEqual(advert.txt["ps"], String(repeating: "ab", count: 16))
        XCTAssertEqual(PhoneAdvert(txt: advert.txt), advert)
        let closed = PhoneAdvert(phoneID: "abc123")
        XCTAssertNil(closed.txt["ps"], "no salt while pairing is closed")
        XCTAssertEqual(PhoneAdvert(txt: closed.txt), closed)
    }

    func testRejectsOldOrBadRecords() {
        XCTAssertNil(PhoneAdvert(txt: [:]), "protocol 3 phones advertise no ID")
        XCTAssertNil(PhoneAdvert(txt: ["id": "x", "ps": "zz"]))
        XCTAssertNil(PhoneAdvert(txt: ["id": "x", "ps": "abab"]), "salt must be 16 bytes")
        XCTAssertEqual(PhoneAdvert(txt: ["id": "x"])?.protocolVersion, 0)
    }
}

final class GateTests: XCTestCase {
    let macID = "0123456789abcdef0123456789abcdef"
    let exporter = Data(repeating: 5, count: 32)
    let hello = ControlMessage.hello(Hello(deviceName: "Phone", posture: .single, panes: []))
    let input = ControlMessage.input(InputEvent(paneID: 0, kind: .text("rm -rf ~")))

    // MARK: Mac side

    func testMacRefusesEverythingBeforeTLS() {
        var gate = SenderGate(phoneID: "p", isPairing: false)
        XCTAssertEqual(gate.receive(input), .close)
        XCTAssertEqual(gate.receive(hello), .close)
    }

    func testMacOnPairedLinkAcceptsSessionAfterTLS() {
        var gate = SenderGate(phoneID: "p", isPairing: false)
        gate.tlsReady()
        XCTAssertTrue(gate.isAuthenticated)
        XCTAssertEqual(gate.receive(hello), .accept)
        XCTAssertEqual(gate.receive(input), .accept)
        XCTAssertEqual(gate.receive(.paired(phoneID: "p", phoneName: "P", key: Data(count: 32))), .close)
    }

    func testMacOnPairingLinkNeedsTheKeyFirst() {
        var gate = SenderGate(phoneID: "p", isPairing: true)
        gate.tlsReady()
        XCTAssertFalse(gate.isAuthenticated)
        XCTAssertEqual(gate.receive(input), .close, "no input before pairing finishes")

        var wrongPhone = SenderGate(phoneID: "p", isPairing: true)
        wrongPhone.tlsReady()
        XCTAssertEqual(wrongPhone.receive(.paired(phoneID: "q", phoneName: "Q", key: Data(count: 32))), .close)

        var shortKey = SenderGate(phoneID: "p", isPairing: true)
        shortKey.tlsReady()
        XCTAssertEqual(shortKey.receive(.paired(phoneID: "p", phoneName: "P", key: Data(count: 8))), .close)

        var ok = SenderGate(phoneID: "p", isPairing: true)
        ok.tlsReady()
        let key = Data(repeating: 9, count: 32)
        XCTAssertEqual(ok.receive(.paired(phoneID: "p", phoneName: " P ", key: key)),
                       .store(PairedPeer(id: "p", name: "P", key: key)))
        XCTAssertTrue(ok.isAuthenticated)
        XCTAssertEqual(ok.receive(input), .accept)
    }

    // MARK: Phone side

    func auth(key: Data, pairing: Bool, macID: String? = nil, exporter: Data? = nil) -> ControlMessage {
        let id = macID ?? self.macID
        return .auth(Auth(macID: id, macName: "Mac", pairing: pairing,
                          proof: PairingCrypto.proof(key: key, exporter: exporter ?? self.exporter, macID: id)))
    }

    func testPhoneNeedsAuthFirst() {
        var gate = ReceiverGate()
        XCTAssertEqual(gate.receive(.streamStarted(paneID: 0, title: "x"), exporter: exporter, pairingKey: nil, known: []), .close)
        gate.tlsReady()
        XCTAssertEqual(gate.receive(.streamStarted(paneID: 0, title: "x"), exporter: exporter, pairingKey: nil, known: []), .close)
    }

    func testPhoneAcceptsKnownMacWithValidProof() {
        let peer = PairedPeer(id: macID, name: "Old name", key: Data(repeating: 1, count: 32))
        var gate = ReceiverGate()
        gate.tlsReady()
        var renamed = peer
        renamed.name = "Mac"
        XCTAssertEqual(gate.receive(auth(key: peer.key, pairing: false), exporter: exporter, pairingKey: nil, known: [peer]),
                       .known(renamed))
        XCTAssertEqual(gate.macID, macID)
        XCTAssertEqual(gate.receive(.streamStarted(paneID: 0, title: "x"), exporter: exporter, pairingKey: nil, known: [peer]), .accept)
        XCTAssertEqual(gate.receive(hello, exporter: exporter, pairingKey: nil, known: [peer]), .close)
    }

    func testPhoneRejectsBadAuth() {
        let peer = PairedPeer(id: macID, name: "Mac", key: Data(repeating: 1, count: 32))
        let pairingKey = Data(repeating: 2, count: 32)
        let cases: [(ControlMessage, Data?)] = [
            (auth(key: Data(repeating: 3, count: 32), pairing: false), nil), // wrong key
            (auth(key: peer.key, pairing: false, exporter: Data(count: 32)), nil), // replayed from another connection
            (auth(key: peer.key, pairing: false, macID: "ffffffffffffffffffffffffffffffff"), nil), // unknown Mac
            (auth(key: peer.key, pairing: false, macID: "short"), nil),
            (auth(key: peer.key, pairing: true), pairingKey), // claims pairing with the wrong key
            (auth(key: pairingKey, pairing: true), nil), // pairing isn't open
            (auth(key: pairingKey, pairing: false), pairingKey), // pairing key used as a Mac key
        ]
        for (message, key) in cases {
            var gate = ReceiverGate()
            gate.tlsReady()
            XCTAssertEqual(gate.receive(message, exporter: exporter, pairingKey: key, known: [peer]), .close)
            XCTAssertNil(gate.macID)
        }
        var noExporter = ReceiverGate()
        noExporter.tlsReady()
        XCTAssertEqual(noExporter.receive(auth(key: peer.key, pairing: false), exporter: nil, pairingKey: nil, known: [peer]), .close)
    }

    func testPhonePairsNewMacWithPairingKey() {
        let pairingKey = PairingCrypto.pairingKey(code: "123456", salt: Data(count: 16), phoneID: "p")
        var gate = ReceiverGate()
        gate.tlsReady()
        XCTAssertEqual(gate.receive(auth(key: pairingKey, pairing: true), exporter: exporter, pairingKey: pairingKey, known: []),
                       .newPairing(macID: macID, macName: "Mac"))
        XCTAssertEqual(gate.macID, macID)
    }

    func testMemoryStore() {
        let store = MemoryPairingStore()
        let id = store.localID()
        XCTAssertEqual(store.localID(), id)
        store.save(PairedPeer(id: "b", name: "B", key: Data()))
        store.save(PairedPeer(id: "a", name: "A", key: Data()))
        XCTAssertEqual(store.peers().map(\.id), ["a", "b"])
        store.remove(id: "a")
        XCTAssertNil(store.peer(id: "a"))
        XCTAssertNotNil(store.peer(id: "b"))
    }
}

#if canImport(Network)
import Network

/// The real TLS-PSK handshake over loopback, as the apps use it.
final class TLSPairingTests: XCTestCase {
    private struct Result {
        var clientReady = false
        var clientTLSFailure: OSStatus?
        var serverReady = false
        var serverTLSFailure: OSStatus?
        var clientExporter: Data?
        var serverExporter: Data?
    }

    private func handshake(server: [PreSharedKey], client: PreSharedKey) throws -> Result {
        let queue = DispatchQueue(label: "test.tls")
        let listener = try NWListener(using: PeerConnection.parameters(keys: server), on: .any)
        let ready = expectation(description: "listener ready")
        let serverDone = expectation(description: "server done")
        let clientDone = expectation(description: "client done")
        var result = Result()
        var serverPeer: PeerConnection?
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { nw in
            let peer = PeerConnection(connection: nw, queue: queue)
            peer.onState = { [unowned peer] state in
                switch state {
                case .ready:
                    result.serverReady = true
                    result.serverExporter = peer.exporter()
                    serverDone.fulfill()
                case .closed:
                    if !peer.wasReady { result.serverTLSFailure = peer.tlsFailure; serverDone.fulfill() }
                case .connecting: break
                }
            }
            serverPeer = peer
            peer.start()
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let peer = PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: port), key: client, queue: queue)
        peer.onState = { [unowned peer] state in
            switch state {
            case .ready:
                result.clientReady = true
                result.clientExporter = peer.exporter()
                clientDone.fulfill()
            case .closed:
                if !peer.wasReady { result.clientTLSFailure = peer.tlsFailure; clientDone.fulfill() }
            case .connecting: break
            }
        }
        peer.start()
        wait(for: [serverDone, clientDone], timeout: 8)
        queue.sync { peer.close() }
        listener.cancel()
        _ = serverPeer
        return queue.sync { result }
    }

    func testRightCodeConnectsAndBothSidesShareTheExporter() throws {
        let salt = PairingCrypto.randomBytes(16)
        let phoneKey = PairingCrypto.pairingKey(code: "424242", salt: salt, phoneID: "p")
        let macKey = PairingCrypto.pairingKey(code: PairingCode.normalize("424 242")!, salt: salt, phoneID: "p")
        let other = PreSharedKey(key: PairingCrypto.newKey(), identity: "0123456789abcdef0123456789abcdef")
        let r = try handshake(server: [other, PreSharedKey(key: phoneKey, identity: PairingCrypto.pairingIdentity)],
                              client: PreSharedKey(key: macKey, identity: PairingCrypto.pairingIdentity))
        XCTAssertTrue(r.clientReady)
        XCTAssertTrue(r.serverReady)
        XCTAssertEqual(r.clientExporter?.count, 32)
        XCTAssertEqual(r.clientExporter, r.serverExporter)
    }

    func testWrongCodeFailsTheHandshakeOnBothSides() throws {
        let salt = PairingCrypto.randomBytes(16)
        let r = try handshake(
            server: [PreSharedKey(key: PairingCrypto.pairingKey(code: "424242", salt: salt, phoneID: "p"), identity: "pair")],
            client: PreSharedKey(key: PairingCrypto.pairingKey(code: "424243", salt: salt, phoneID: "p"), identity: "pair"))
        XCTAssertFalse(r.clientReady)
        XCTAssertFalse(r.serverReady)
        XCTAssertNotNil(r.serverTLSFailure)
        XCTAssertNotEqual(r.serverTLSFailure, PeerConnection.unknownIdentityStatus, "counts as a wrong code")
        XCTAssertNotNil(r.clientTLSFailure)
    }

    func testForgottenMacIsAnUnknownIdentity() throws {
        let r = try handshake(server: [PreSharedKey(key: PairingCrypto.newKey(), identity: "aa")],
                              client: PreSharedKey(key: PairingCrypto.newKey(), identity: "bb"))
        XCTAssertFalse(r.serverReady)
        XCTAssertEqual(r.serverTLSFailure, PeerConnection.unknownIdentityStatus)
    }

    func testPlainTCPClientNeverGetsIn() throws {
        let queue = DispatchQueue(label: "test.plain")
        let key = PreSharedKey(key: PairingCrypto.newKey(), identity: "aa")
        let listener = try NWListener(using: PeerConnection.parameters(keys: [key]), on: .any)
        let ready = expectation(description: "listener ready")
        let serverClosed = expectation(description: "server closed")
        var serverPeer: PeerConnection?
        var serverGotReady = false
        var serverGotPacket = false
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { nw in
            let peer = PeerConnection(connection: nw, queue: queue)
            peer.onPacket = { _ in serverGotPacket = true }
            peer.onState = { state in
                if state == .ready { serverGotReady = true }
                if state == .closed { serverClosed.fulfill() }
            }
            serverPeer = peer
            peer.start()
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        // An old (protocol 3) Mac or an attacker: plain TCP, sends a framed input packet straight away.
        let plain = NWConnection(to: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(listener.port)), using: .tcp)
        let packet = try PacketCoder.encode(.control(.input(InputEvent(paneID: 0, kind: .text("hi")))))
        plain.stateUpdateHandler = { if case .ready = $0 { plain.send(content: packet, completion: .idempotent) } }
        plain.start(queue: queue)
        wait(for: [serverClosed], timeout: 8)
        queue.sync {
            XCTAssertFalse(serverGotReady)
            XCTAssertFalse(serverGotPacket)
        }
        plain.cancel()
        listener.cancel()
        _ = serverPeer
    }
}
#endif
