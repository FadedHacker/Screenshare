import CryptoKit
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
    func testDisplayAndSpoken() {
        XCTAssertEqual(PairingCode.display("012345"), "012 345")
        XCTAssertEqual(PairingCode.display("12"), "12")
        XCTAssertEqual(PairingCode.spoken("012345"), "0 1 2 3 4 5")
    }
}

final class PairingCryptoTests: XCTestCase {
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
        XCTAssertTrue(PairingCrypto.isValidID(id))
        XCTAssertFalse(PairingCrypto.isValidID("short"))
        XCTAssertFalse(PairingCrypto.isValidID(id.uppercased()), "one spelling per ID")
        XCTAssertFalse(PairingCrypto.isValidID("+f" + id.dropFirst(2)))
        XCTAssertFalse(PairingCrypto.isValidID(id + "00"))
        XCTAssertNotEqual(id, PairingCrypto.newID())
        XCTAssertEqual(Hex.decode(Hex.encode(Data([0, 1, 0xab, 0xff]))), Data([0, 1, 0xab, 0xff]))
        XCTAssertNil(Hex.decode("abc"))
        XCTAssertNil(Hex.decode("zz"))
    }

    func testCommitmentBindsKeyAndNonce() {
        let key = Data(repeating: 1, count: 32), nonce = Data(repeating: 2, count: 32)
        let c = PairingCrypto.commitment(publicKey: key, nonce: nonce)
        XCTAssertEqual(c.count, 32)
        XCTAssertEqual(c, PairingCrypto.commitment(publicKey: key, nonce: nonce))
        XCTAssertNotEqual(c, PairingCrypto.commitment(publicKey: key, nonce: Data(repeating: 3, count: 32)))
        XCTAssertNotEqual(c, PairingCrypto.commitment(publicKey: Data(repeating: 3, count: 32), nonce: nonce))
    }

    func testSASIsSixDigitsWithLeadingZeros() {
        let codes = (0..<3000).map { i in PairingCrypto.sas(transcript: Data("t\(i)".utf8)) }
        XCTAssertTrue(codes.allSatisfy { $0.count == 6 && $0.allSatisfy(\.isASCII) && Int($0) != nil })
        XCTAssertTrue(codes.contains { $0.hasPrefix("0") })
        XCTAssertGreaterThan(Set(codes).count, 2980)
        XCTAssertEqual(PairingCrypto.sas(transcript: Data("x".utf8)), PairingCrypto.sas(transcript: Data("x".utf8)))
    }

    func testPublicPairingKeyIsFixed() {
        XCTAssertEqual(PairingCrypto.publicPairingKey.count, 32)
        XCTAssertEqual(PairingCrypto.publicPairingKey, Data(SHA256.hash(data: Data("screenshare public pairing psk 5".utf8))))
    }
}

final class PairingSessionTests: XCTestCase {
    let macID = "0123456789abcdef0123456789abcdef"
    let phoneID = "fedcba9876543210fedcba9876543210"
    let binding = Data(repeating: 5, count: 32)

    static func key(_ byte: UInt8) -> Curve25519.KeyAgreement.PrivateKey {
        try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
    }

    func mac(_ byte: UInt8 = 1, binding: Data? = nil, phoneID: String? = nil, macID: String? = nil) -> PairingSession {
        PairingSession(macID: macID ?? self.macID, macName: "Mac", phoneID: phoneID ?? self.phoneID,
                       channelBinding: binding ?? self.binding, privateKey: Self.key(byte), nonce: Data(repeating: byte, count: 32))
    }

    func phone(_ byte: UInt8 = 2, binding: Data? = nil, phoneID: String? = nil) -> PairingSession {
        PairingSession(phoneID: phoneID ?? self.phoneID, phoneName: "Phone", channelBinding: binding ?? self.binding,
                       privateKey: Self.key(byte), nonce: Data(repeating: byte, count: 32))
    }

    /// Runs the exchange up to the comparison.
    func exchange(_ m: inout PairingSession, _ p: inout PairingSession) {
        let keyMsg = p.receive(m.startMessage!)
        XCTAssertEqual(keyMsg.count, 1)
        let reveal = m.receive(keyMsg[0])
        XCTAssertEqual(reveal.count, 1)
        XCTAssertEqual(p.receive(reveal[0]), [])
    }

    func testHonestPairing() throws {
        var m = mac(), p = phone()
        exchange(&m, &p)
        let sas = try XCTUnwrap(m.sas)
        XCTAssertEqual(p.sas, sas, "both screens show the same code")
        XCTAssertEqual(m.peerName, "Phone")
        XCTAssertEqual(p.peerName, "Mac")

        // Nothing is derived or stored until both users tap Match.
        let macConfirm = m.confirm()
        XCTAssertEqual(m.phase, .comparing(sas: sas, confirmedHere: true))
        XCTAssertEqual(p.receive(macConfirm[0]), [])
        XCTAssertEqual(p.phase, .comparing(sas: sas, confirmedHere: false), "the phone's user hasn't tapped yet")
        let phoneConfirm = p.confirm()
        guard case .paired(let macOnPhone) = p.phase else { return XCTFail("phone not paired: \(p.phase)") }
        XCTAssertEqual(m.receive(phoneConfirm[0]), [])
        guard case .paired(let phoneOnMac) = m.phase else { return XCTFail("mac not paired: \(m.phase)") }

        XCTAssertEqual(macOnPhone.id, macID)
        XCTAssertEqual(phoneOnMac.id, phoneID)
        XCTAssertEqual(macOnPhone.key, phoneOnMac.key, "both derive the same long-term key")
        XCTAssertEqual(macOnPhone.key.count, 32)
        XCTAssertNotEqual(macOnPhone.key, PairingCrypto.publicPairingKey)
        XCTAssertEqual(m.receive(.pairReject), [], "a finished session ignores everything")
        XCTAssertEqual(m.phase, .paired(phoneOnMac))
    }

    func testPhoneConfirmingFirstAlsoWorks() {
        var m = mac(), p = phone()
        exchange(&m, &p)
        let pc = p.confirm()
        XCTAssertFalse(p.isFinished)
        XCTAssertEqual(m.receive(pc[0]), [])
        XCTAssertFalse(m.isFinished, "the Mac's user hasn't tapped yet")
        let mc = m.confirm()
        XCTAssertNotNil({ if case .paired = m.phase { return true }; return nil }())
        _ = p.receive(mc[0])
        XCTAssertNotNil({ if case .paired = p.phase { return true }; return nil }())
    }

    func testFreshKeysEachSessionGiveDifferentCodesAndKeys() {
        var m1 = PairingSession(macID: macID, macName: "Mac", phoneID: phoneID, channelBinding: binding)
        var p1 = PairingSession(phoneID: phoneID, phoneName: "Phone", channelBinding: binding)
        var m2 = PairingSession(macID: macID, macName: "Mac", phoneID: phoneID, channelBinding: binding)
        var p2 = PairingSession(phoneID: phoneID, phoneName: "Phone", channelBinding: binding)
        XCTAssertNotEqual(m1.startMessage, m2.startMessage, "a fresh key and nonce, so a fresh commitment")
        exchange(&m1, &p1)
        exchange(&m2, &p2)
        XCTAssertEqual(m1.sas, p1.sas)
        XCTAssertEqual(m2.sas, p2.sas)
        _ = p1.receive(m1.confirm()[0]); _ = m1.receive(p1.confirm()[0])
        _ = p2.receive(m2.confirm()[0]); _ = m2.receive(p2.confirm()[0])
        guard case .paired(let k1) = m1.phase, case .paired(let k2) = m2.phase else { return XCTFail() }
        XCTAssertNotEqual(k1.key, k2.key)
    }

    /// A man in the middle swaps the phone's public key for its own. The Mac and the phone end up
    /// with different codes, and the Mac's Match tag doesn't check out on the phone.
    func testAttackerSubstitutingAKeyGetsDifferentCodes() throws {
        var m = mac(), p = phone()
        let attacker = Self.key(9)
        let keyMsg = p.receive(m.startMessage!)
        guard case .pairKey(var forged) = keyMsg[0] else { return XCTFail() }
        forged.publicKey = attacker.publicKey.rawRepresentation
        let reveal = m.receive(.pairKey(forged))
        XCTAssertEqual(p.receive(reveal[0]), [], "the commitment itself was forwarded unchanged")
        let macSAS = try XCTUnwrap(m.sas), phoneSAS = try XCTUnwrap(p.sas)
        XCTAssertNotEqual(macSAS, phoneSAS)
        // Even if the Mac's user taps Match anyway, the phone refuses the tag.
        XCTAssertEqual(p.receive(m.confirm()[0]), [.pairReject])
        XCTAssertEqual(p.failure, .badConfirmation)
    }

    /// A full man in the middle: its own session with each side (as the phone to the Mac, and as
    /// the Mac to the phone). It can't make the two codes equal, and can't forward a tag.
    func testFullManInTheMiddleIsCaught() throws {
        var m = mac(), p = phone()
        var fakePhone = phone(7)
        var fakeMac = mac(8)
        // Mac ↔ fake phone.
        let r1 = m.receive(fakePhone.receive(m.startMessage!)[0])
        _ = fakePhone.receive(r1[0])
        // Fake Mac ↔ phone.
        let r2 = fakeMac.receive(p.receive(fakeMac.startMessage!)[0])
        _ = p.receive(r2[0])
        XCTAssertEqual(m.sas, fakePhone.sas)
        XCTAssertEqual(p.sas, fakeMac.sas)
        XCTAssertNotEqual(try XCTUnwrap(m.sas), try XCTUnwrap(p.sas), "what the two users compare differs")
        // Relaying the real Mac's tag to the phone doesn't work either.
        XCTAssertEqual(p.receive(m.confirm()[0]), [.pairReject])
        XCTAssertEqual(p.failure, .badConfirmation)
    }

    func testRelayBetweenTwoTLSSessionsChangesTheCode() throws {
        // A relay that terminates TLS on both sides has two different exporters.
        var m = mac(binding: Data(repeating: 1, count: 32)), p = phone(binding: Data(repeating: 2, count: 32))
        exchange(&m, &p)
        XCTAssertNotEqual(try XCTUnwrap(m.sas), try XCTUnwrap(p.sas))
    }

    func testBadCommitmentIsRefused() {
        var m = mac(), p = phone()
        let reveal = m.receive(p.receive(m.startMessage!)[0])
        guard case .pairReveal(let key, _) = reveal[0] else { return XCTFail() }
        XCTAssertEqual(p.receive(.pairReveal(publicKey: key, nonce: Data(repeating: 0xee, count: 32))), [.pairReject])
        XCTAssertEqual(p.failure, .badCommitment)
        XCTAssertNil(p.sas)

        var p2 = phone()
        _ = p2.receive(mac().startMessage!)
        XCTAssertEqual(p2.receive(.pairReveal(publicKey: Self.key(3).publicKey.rawRepresentation, nonce: Data(repeating: 1, count: 32))),
                       [.pairReject], "a different key than the one committed to")
        XCTAssertEqual(p2.failure, .badCommitment)
    }

    func testReplayedMessagesAreRefused() {
        // Session 1 completes honestly; its messages are recorded.
        var m1 = mac(1), p1 = phone(2)
        let start1 = m1.startMessage!
        let reveal1 = m1.receive(p1.receive(start1)[0])[0]
        _ = p1.receive(reveal1)
        let confirm1 = m1.confirm()[0]

        // Replaying session 1's reveal into a new session (new commitment) fails.
        var m2 = mac(3), p2 = phone(4)
        _ = p2.receive(m2.startMessage!)
        XCTAssertEqual(p2.receive(reveal1), [.pairReject])
        XCTAssertEqual(p2.failure, .badCommitment)

        // Replaying session 1's Match tag into a new session fails.
        var m3 = mac(5), p3 = phone(6)
        exchange(&m3, &p3)
        XCTAssertEqual(p3.receive(confirm1), [.pairReject])
        XCTAssertEqual(p3.failure, .badConfirmation)

        // The same message twice in one session fails.
        var p4 = phone()
        let start = mac().startMessage!
        _ = p4.receive(start)
        XCTAssertEqual(p4.receive(start), [.pairReject])
        XCTAssertEqual(p4.failure, .unexpectedMessage)

        var m5 = mac(), p5 = phone()
        exchange(&m5, &p5)
        let tag = m5.confirm()[0]
        _ = p5.receive(tag)
        XCTAssertEqual(p5.receive(tag), [.pairReject], "a second Match tag")
        XCTAssertEqual(p5.failure, .unexpectedMessage)
    }

    func testOutOfOrderOrForeignMessagesEndTheSession() {
        let cases: [ControlMessage] = [
            .input(InputEvent(paneID: 0, kind: .text("rm -rf ~"))),
            .hello(Hello(deviceName: "x", posture: .single, panes: [])),
            .pairReveal(publicKey: Data(count: 32), nonce: Data(count: 32)),
            .pairConfirm(tag: Data(count: 32)),
            .pairKey(PairKey(phoneID: phoneID, phoneName: "P", publicKey: Data(count: 32), nonce: Data(count: 32))),
            .auth(Auth(macID: macID, macName: "M", proof: Data())),
        ]
        for message in cases {
            var p = phone()
            XCTAssertEqual(p.receive(message), [.pairReject], "\(message)")
            XCTAssertEqual(p.failure, .unexpectedMessage)
        }
        var m = mac()
        XCTAssertEqual(m.receive(.input(InputEvent(paneID: 0, kind: .text("x")))), [.pairReject])
        var bad = phone()
        XCTAssertEqual(bad.receive(.pairStart(PairStart(macID: "nothex", macName: "M", commitment: Data(count: 32)))), [.pairReject])
    }

    func testWrongPhoneAndBadKeysAreRefused() {
        var m = mac(), p = phone(phoneID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        XCTAssertEqual(m.receive(p.receive(m.startMessage!)[0]), [.pairReject])
        XCTAssertEqual(m.failure, .wrongPeer)

        for key in [Data(count: 32), Data(count: 5), Self.key(1).publicKey.rawRepresentation] {
            var m2 = mac()
            let message = ControlMessage.pairKey(PairKey(phoneID: phoneID, phoneName: "P", publicKey: key, nonce: Data(repeating: 1, count: 32)))
            XCTAssertEqual(m2.receive(message), [.pairReject])
            XCTAssertEqual(m2.failure, .badKey, "zero, short, and the Mac's own key reflected back")
        }
    }

    func testUserRejects() {
        var m = mac(), p = phone()
        exchange(&m, &p)
        XCTAssertEqual(p.reject(), [.pairReject])
        XCTAssertEqual(p.failure, .rejectedHere)
        XCTAssertEqual(p.confirm(), [], "no Match after Doesn't match")
        XCTAssertEqual(m.receive(.pairReject), [])
        XCTAssertEqual(m.failure, .rejectedByPeer)
        XCTAssertEqual(m.confirm(), [])

        // Rejecting after tapping Match on the other side still stops both.
        var m2 = mac(), p2 = phone()
        exchange(&m2, &p2)
        _ = p2.receive(m2.confirm()[0])
        XCTAssertEqual(p2.reject(), [.pairReject])
        _ = m2.receive(.pairReject)
        XCTAssertEqual(m2.failure, .rejectedByPeer)

        var m3 = mac()
        m3.abandon()
        XCTAssertEqual(m3.failure, .rejectedByPeer)
    }

    func testConfirmBeforeTheCodesAreShownDoesNothing() {
        var m = mac()
        XCTAssertEqual(m.confirm(), [])
        XCTAssertEqual(m.phase, .awaitingKey)
        var p = phone()
        XCTAssertEqual(p.confirm(), [])
    }
}

final class PairingRateLimiterTests: XCTestCase {
    func testLockoutAfterThreeFailuresThenDoubles() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var limiter = PairingRateLimiter(attempts: 3, initialLockout: 30, maximumLockout: 100)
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

    func testOpenStaysOpenUntilItExpires() {
        var window = PairingWindow()
        XCTAssertTrue(window.open(now: t0))
        XCTAssertTrue(window.isOpen)
        XCTAssertFalse(window.open(now: t0.addingTimeInterval(10)), "already open")
        XCTAssertEqual(window.nextDeadline, t0.addingTimeInterval(PairingWindow.lifetime))
        let end = t0.addingTimeInterval(PairingWindow.lifetime)
        XCTAssertTrue(window.tick(now: end, wanted: true))
        XCTAssertEqual(window.state, .open(until: end.addingTimeInterval(PairingWindow.lifetime)), "reopened while wanted")
        XCTAssertTrue(window.tick(now: end.addingTimeInterval(PairingWindow.lifetime), wanted: false))
        XCTAssertEqual(window.state, .closed)
    }

    func testFailedSessionsLockOut() {
        var window = PairingWindow()
        window.open(now: t0)
        XCTAssertFalse(window.sessionFailed(now: t0))
        XCTAssertFalse(window.sessionFailed(now: t0))
        XCTAssertTrue(window.isOpen, "a couple of failures keep it open")
        XCTAssertTrue(window.sessionFailed(now: t0))
        XCTAssertEqual(window.state, .lockedOut(until: t0.addingTimeInterval(30)))
        XCTAssertFalse(window.isOpen)

        // Reopening or closing during the lockout doesn't get around it.
        XCTAssertFalse(window.open(now: t0.addingTimeInterval(5)))
        XCTAssertFalse(window.close())
        XCTAssertFalse(window.tick(now: t0.addingTimeInterval(29), wanted: true))
        XCTAssertFalse(window.sessionFailed(now: t0.addingTimeInterval(29)))

        XCTAssertTrue(window.tick(now: t0.addingTimeInterval(30), wanted: true))
        XCTAssertTrue(window.isOpen)
    }

    func testPairingClosesAndResetsTheCount() {
        var window = PairingWindow()
        window.open(now: t0)
        window.sessionFailed(now: t0)
        window.sessionFailed(now: t0)
        window.paired(macID: "m", now: t0)
        XCTAssertEqual(window.limiter.failures, 0)
        XCTAssertTrue(window.isOpen, "stays pairable until the new Mac's first login")
        XCTAssertEqual(window.awaitingFirstLogin, "m")
        XCTAssertFalse(window.macAuthenticated("other", wanted: false), "another Mac logging in confirms nothing")
        XCTAssertTrue(window.isOpen)
        XCTAssertTrue(window.macAuthenticated("m", wanted: false))
        XCTAssertEqual(window.state, .closed)
        XCTAssertNil(window.awaitingFirstLogin)
    }

    func testMacThatMissedTheLastTagCanPairAgain() {
        // The phone saved the Mac, but the Mac never got the phone's tag and saved nothing.
        var window = PairingWindow()
        window.open(now: t0)
        window.paired(macID: "m", now: t0.addingTimeInterval(10))
        // It never logs in; it pairs again a bit later, which works because pairing is still open.
        XCTAssertFalse(window.tick(now: t0.addingTimeInterval(60), wanted: false))
        XCTAssertTrue(window.isOpen)
        window.paired(macID: "m", now: t0.addingTimeInterval(60))
        XCTAssertTrue(window.macAuthenticated("m", wanted: false))
        XCTAssertFalse(window.isOpen)
    }

    func testPairingClosesWhenTheNewMacNeverLogsIn() {
        var window = PairingWindow()
        window.paired(macID: "m", now: t0)
        XCTAssertTrue(window.tick(now: t0.addingTimeInterval(PairingWindow.lifetime), wanted: false))
        XCTAssertEqual(window.state, .closed)
        XCTAssertNil(window.awaitingFirstLogin)
    }

    func testLoginKeepsPairingOpenWhileTheUserWantsIt() {
        var window = PairingWindow()
        window.paired(macID: "m", now: t0)
        XCTAssertFalse(window.macAuthenticated("m", wanted: true))
        XCTAssertTrue(window.isOpen)
        XCTAssertNil(window.awaitingFirstLogin)
    }

    func testCloseWhenNotWanted() {
        var window = PairingWindow()
        window.open(now: t0)
        XCTAssertTrue(window.close())
        XCTAssertFalse(window.tick(now: t0, wanted: false))
        XCTAssertEqual(window.state, .closed)
    }
}

final class MacPairingLedgerTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1000)
    let phone = "0123456789abcdef0123456789abcdef"

    func testProvisionalUntilTheFirstAuthenticatedConnect() {
        var ledger = MacPairingLedger()
        ledger.attemptEnded(phoneID: phone, .failed, now: t0)
        ledger.attemptEnded(phoneID: phone, .paired, now: t0)
        XCTAssertTrue(ledger.isProvisional(phone))
        XCTAssertEqual(ledger.limiter(for: phone).failures, 0, "pairing resets the count")
        XCTAssertEqual(ledger.authenticated(phoneID: phone), .confirmed)
        XCTAssertFalse(ledger.isProvisional(phone))
        XCTAssertEqual(ledger.authenticated(phoneID: phone), .unchanged)
        XCTAssertEqual(ledger.handshakeRefused(phoneID: phone), .unchanged,
                       "a confirmed pairing is never deleted automatically")
    }

    func testProvisionalKeyIsDroppedWhenThePhoneRefusesIt() {
        // The Mac saved the phone, but the phone never got the Mac's tag and saved nothing.
        var ledger = MacPairingLedger()
        ledger.attemptEnded(phoneID: phone, .paired, now: t0)
        XCTAssertEqual(ledger.handshakeRefused(phoneID: phone), .dropKey)
        XCTAssertFalse(ledger.isProvisional(phone))
        XCTAssertEqual(ledger.handshakeRefused(phoneID: phone), .unchanged)
    }

    func testForgetClearsEverything() {
        var ledger = MacPairingLedger()
        ledger.attemptEnded(phoneID: phone, .paired, now: t0)
        ledger.attemptEnded(phoneID: "other", .failed, now: t0)
        ledger.forget(phoneID: phone)
        ledger.forget(phoneID: "other")
        XCTAssertTrue(ledger.limiters.isEmpty)
        XCTAssertTrue(ledger.provisional.isEmpty)
        XCTAssertEqual(ledger.global.failures, 1, "forgetting a phone doesn't forgive the Mac-wide count")
    }

    func testFailuresAreCountedPerPhoneID() {
        var ledger = MacPairingLedger()
        for _ in 0..<3 { ledger.attemptEnded(phoneID: phone, .failed, now: t0) }
        XCTAssertEqual(ledger.remaining(for: phone, now: t0), 30)
        XCTAssertEqual(ledger.remaining(for: "another phone with the same name", now: t0), 0)
        ledger.attemptEnded(phoneID: "b", .failed, now: t0)
        XCTAssertEqual(ledger.limiter(for: "b").failures, 1)
    }

    func testAttemptsThatNeverReachedThePhoneDontCount() {
        var ledger = MacPairingLedger()
        for _ in 0..<10 { ledger.attemptEnded(phoneID: phone, .unreached, now: t0) }
        XCTAssertEqual(ledger.remaining(for: phone, now: t0), 0)
        XCTAssertEqual(ledger.limiter(for: phone).failures, 0)
        XCTAssertEqual(ledger, MacPairingLedger(), "not counted per ID or globally")
    }

    // MARK: R4-1: global limit and bounded storage

    func id(_ n: Int) -> String { String(format: "%032x", n) }

    func testRotatingPhoneIDsHitsTheGlobalLimit() {
        var ledger = MacPairingLedger()
        for n in 0..<5 { ledger.attemptEnded(phoneID: id(n), .failed, now: t0) }
        XCTAssertEqual(ledger.wait(for: id(99), now: t0).seconds, 0, "5 failures over 5 IDs: not yet")
        ledger.attemptEnded(phoneID: id(5), .failed, now: t0)
        for n in 0..<6 { XCTAssertEqual(ledger.remaining(for: id(n), now: t0), 0, "no single ID is locked") }
        let wait = ledger.wait(for: id(100), now: t0)
        XCTAssertEqual(wait, MacPairingLedger.Wait(seconds: 30, isGlobal: true), "a brand-new ID still has to wait")
        XCTAssertEqual(ledger.wait(for: nil, now: t0).seconds, 30)
        // The next round doubles, like the per-ID limiter.
        let t1 = t0.addingTimeInterval(30)
        XCTAssertEqual(ledger.wait(for: id(100), now: t1).seconds, 0)
        for n in 10..<16 { ledger.attemptEnded(phoneID: id(n), .failed, now: t1) }
        XCTAssertEqual(ledger.wait(for: id(200), now: t1).seconds, 60)
    }

    func testWaitIsTheLongerOfPerIDAndGlobal() {
        var ledger = MacPairingLedger()
        for _ in 0..<3 { ledger.attemptEnded(phoneID: phone, .failed, now: t0) }
        XCTAssertEqual(ledger.wait(for: phone, now: t0), MacPairingLedger.Wait(seconds: 30, isGlobal: false))
        XCTAssertEqual(ledger.wait(for: id(1), now: t0).seconds, 0, "another phone can still be paired")
        for _ in 0..<3 { ledger.attemptEnded(phoneID: id(1), .failed, now: t0.addingTimeInterval(10)) }
        XCTAssertEqual(ledger.wait(for: phone, now: t0.addingTimeInterval(10)), MacPairingLedger.Wait(seconds: 30, isGlobal: true))
    }

    func testUnreachedDoesntCountGloballyAndPairingResetsIt() {
        var ledger = MacPairingLedger()
        for n in 0..<20 { ledger.attemptEnded(phoneID: id(n), .unreached, now: t0) }
        XCTAssertEqual(ledger.global.failures, 0)
        for n in 0..<5 { ledger.attemptEnded(phoneID: id(n), .failed, now: t0) }
        ledger.attemptEnded(phoneID: phone, .paired, now: t0)
        XCTAssertEqual(ledger.global, PairingRateLimiter(attempts: MacPairingLedger.globalAttempts))
        ledger.attemptEnded(phoneID: id(9), .failed, now: t0)
        XCTAssertEqual(ledger.wait(for: id(9), now: t0).seconds, 0, "the count started over")
    }

    func testRealPhonePairsAfterTheGlobalLockoutEnds() {
        var ledger = MacPairingLedger()
        for n in 0..<6 { ledger.attemptEnded(phoneID: id(n), .failed, now: t0) }
        XCTAssertGreaterThan(ledger.wait(for: phone, now: t0).seconds, 0, "the real phone waits too")
        let later = t0.addingTimeInterval(30)
        XCTAssertEqual(ledger.wait(for: phone, now: later).seconds, 0)
        ledger.attemptEnded(phoneID: phone, .paired, now: later)
        XCTAssertTrue(ledger.isProvisional(phone))
        XCTAssertEqual(ledger.authenticated(phoneID: phone), .confirmed)
        XCTAssertEqual(ledger.wait(for: phone, now: later).seconds, 0)
    }

    func testExpiredEntriesArePruned() {
        var ledger = MacPairingLedger()
        for _ in 0..<3 { ledger.attemptEnded(phoneID: phone, .failed, now: t0) }
        ledger.attemptEnded(phoneID: id(1), .failed, now: t0)
        // Over an hour later, neither is locked and neither failed recently: both go.
        ledger.attemptEnded(phoneID: id(2), .failed, now: t0.addingTimeInterval(3601))
        XCTAssertEqual(Set(ledger.limiters.keys), [id(2)])
        // A recent partial count is kept.
        ledger.attemptEnded(phoneID: id(3), .failed, now: t0.addingTimeInterval(3602))
        XCTAssertEqual(Set(ledger.limiters.keys), [id(2), id(3)])
    }

    func testPerIDListIsCappedOldestFirst() {
        var ledger = MacPairingLedger()
        for n in 0..<40 {
            // Pairing in between keeps the global limiter from locking, so every attempt is recorded.
            ledger.attemptEnded(phoneID: id(n), .failed, now: t0.addingTimeInterval(Double(n)))
            if n % 5 == 4 { ledger.attemptEnded(phoneID: phone, .paired, now: t0.addingTimeInterval(Double(n))) }
        }
        XCTAssertEqual(ledger.limiters.count, MacPairingLedger.maxTrackedPhones)
        XCTAssertEqual(Set(ledger.limiters.keys), Set((24..<40).map(id)), "the newest are kept")
        XCTAssertTrue(ledger.isProvisional(phone), "provisional entries are never pruned")
    }

    func testEvictingALockedIDNeverEndsItsLockoutEarly() throws {
        let cap = MacPairingLedger.maxTrackedPhones
        // Fill the list with locked-out IDs (pairing in between so the global limiter isn't what stops them).
        var ledger = MacPairingLedger()
        for n in 0..<cap {
            for _ in 0..<3 { ledger.attemptEnded(phoneID: id(n), .failed, now: t0.addingTimeInterval(Double(n))) }
            ledger.attemptEnded(phoneID: phone, .paired, now: t0.addingTimeInterval(Double(n)))
        }
        let now = t0.addingTimeInterval(Double(cap))
        XCTAssertEqual(ledger.limiters.count, cap)
        // A new ID is the one evicted (it isn't locked), and its failure still counts globally.
        ledger.attemptEnded(phoneID: id(500), .failed, now: now)
        XCTAssertEqual(ledger.limiters.count, cap)
        XCTAssertNil(ledger.limiters[id(500)])
        XCTAssertGreaterThan(ledger.remaining(for: id(0), now: now), 0, "locked IDs stay")
        XCTAssertEqual(ledger.global.failures, 1)

        // More locked entries than the cap (only from a saved ledger) evict the lockout that ends
        // soonest, and that lockout moves onto the whole Mac.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ledger)) as? [String: Any])
        var limiters = try XCTUnwrap(json["limiters"] as? [String: Any])
        limiters[id(999)] = limiters[id(cap - 1)]
        json["limiters"] = limiters
        let loaded = try JSONDecoder().decode(MacPairingLedger.self, from: JSONSerialization.data(withJSONObject: json))
            .clamped(now: now)
        XCTAssertEqual(loaded.limiters.count, cap)
        XCTAssertNil(loaded.limiters[id(0)], "the soonest-ending lockout was evicted...")
        XCTAssertEqual(loaded.wait(for: id(0), now: now), MacPairingLedger.Wait(seconds: 30 - Double(cap), isGlobal: true),
                       "...and it still runs to its end, for every phone")
        // A real pairing afterwards doesn't cut a carried lockout short.
        var paired = loaded
        paired.attemptEnded(phoneID: phone, .paired, now: now)
        XCTAssertEqual(paired.wait(for: id(0), now: now).seconds, 30 - Double(cap))
    }

    func testOlderSavedLedgerWithoutGlobalStillLoads() throws {
        let old = #"{"limiters":{"a":{"attempts":3,"initialLockout":30,"maximumLockout":3600,"failures":0,"lockouts":1,"lockedUntil":10}},"provisional":["b"]}"#
        let ledger = try JSONDecoder().decode(MacPairingLedger.self, from: Data(old.utf8))
        XCTAssertEqual(ledger.global, PairingRateLimiter(attempts: MacPairingLedger.globalAttempts))
        XCTAssertNotNil(ledger.limiters["a"]?.lockedUntil)
        XCTAssertTrue(ledger.isProvisional("b"))
    }
}

final class LockoutPersistenceTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1000)
    var defaults: UserDefaults!
    var suite: String!

    override func setUp() {
        suite = "screenshare-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testLimiterRoundTrip() throws {
        var limiter = PairingRateLimiter()
        for _ in 0..<3 { limiter.recordFailure(now: t0) }
        limiter.recordFailure(now: t0.addingTimeInterval(40))
        let decoded = try JSONDecoder().decode(PairingRateLimiter.self, from: JSONEncoder().encode(limiter))
        XCTAssertEqual(decoded, limiter)
    }

    func testPhoneLockoutSurvivesARelaunch() {
        var window = PairingWindow()
        window.open(now: t0)
        for _ in 0..<3 { window.sessionFailed(now: t0) }
        LockoutPersistence.save(window.limiter, to: defaults)

        // Relaunch: a new window from what was saved is still locked out, and stays so if reopened.
        var relaunched = PairingWindow(limiter: LockoutPersistence.loadLimiter(from: defaults, now: t0.addingTimeInterval(5)))
        relaunched.tick(now: t0.addingTimeInterval(5), wanted: true)
        XCTAssertEqual(relaunched.state, .lockedOut(until: t0.addingTimeInterval(30)))
        XCTAssertFalse(relaunched.isOpen)
        XCTAssertTrue(relaunched.tick(now: t0.addingTimeInterval(30), wanted: true))
        XCTAssertTrue(relaunched.isOpen)
        // The doubling continues where it left off.
        for _ in 0..<3 { relaunched.sessionFailed(now: t0.addingTimeInterval(30)) }
        XCTAssertEqual(relaunched.limiter.remaining(now: t0.addingTimeInterval(30)), 60)
    }

    func testMacLedgerSurvivesARelaunch() {
        var ledger = MacPairingLedger()
        for _ in 0..<3 { ledger.attemptEnded(phoneID: "a", .failed, now: t0) }
        ledger.attemptEnded(phoneID: "b", .paired, now: t0)
        LockoutPersistence.save(ledger, to: defaults)

        var relaunched = LockoutPersistence.loadLedger(from: defaults, now: t0.addingTimeInterval(1))
        XCTAssertEqual(relaunched, ledger)
        XCTAssertEqual(relaunched.remaining(for: "a", now: t0.addingTimeInterval(1)), 29)
        XCTAssertEqual(relaunched.handshakeRefused(phoneID: "b"), .dropKey, "still provisional after a relaunch")
    }

    func testLoadClampsALockoutFromTheFuture() {
        var limiter = PairingRateLimiter(maximumLockout: 3600)
        for _ in 0..<3 { limiter.recordFailure(now: t0.addingTimeInterval(1_000_000)) } // clock was far ahead
        LockoutPersistence.save(limiter, to: defaults)
        var ledger = MacPairingLedger()
        for _ in 0..<3 { ledger.attemptEnded(phoneID: "a", .failed, now: t0.addingTimeInterval(1_000_000)) }
        LockoutPersistence.save(ledger, to: defaults)

        XCTAssertEqual(LockoutPersistence.loadLimiter(from: defaults, now: t0).remaining(now: t0), 3600)
        XCTAssertEqual(LockoutPersistence.loadLedger(from: defaults, now: t0).remaining(for: "a", now: t0), 3600)

        var global = MacPairingLedger()
        for n in 0..<6 { global.attemptEnded(phoneID: "g\(n)", .failed, now: t0.addingTimeInterval(1_000_000)) }
        LockoutPersistence.save(global, to: defaults)
        XCTAssertEqual(LockoutPersistence.loadLedger(from: defaults, now: t0).wait(for: "new", now: t0),
                       MacPairingLedger.Wait(seconds: 3600, isGlobal: true), "the global lockout is clamped too")
    }

    func testGlobalLockoutSurvivesARelaunch() {
        var ledger = MacPairingLedger()
        for n in 0..<6 { ledger.attemptEnded(phoneID: "fake\(n)", .failed, now: t0) }
        LockoutPersistence.save(ledger, to: defaults)
        let relaunched = LockoutPersistence.loadLedger(from: defaults, now: t0.addingTimeInterval(5))
        XCTAssertEqual(relaunched.wait(for: "fake99", now: t0.addingTimeInterval(5)),
                       MacPairingLedger.Wait(seconds: 25, isGlobal: true))
        XCTAssertEqual(relaunched.wait(for: "fake99", now: t0.addingTimeInterval(30)).seconds, 0)
    }

    func testNothingSavedOrGarbageLoadsAFreshState() {
        XCTAssertEqual(LockoutPersistence.loadLimiter(from: defaults), PairingRateLimiter())
        defaults.set(Data("nope".utf8), forKey: LockoutPersistence.macLedgerKey)
        XCTAssertEqual(LockoutPersistence.loadLedger(from: defaults), MacPairingLedger())
    }
}

final class PhoneAdvertTests: XCTestCase {
    func testRoundTrip() {
        let advert = PhoneAdvert(phoneID: PairingCrypto.newID(), pairable: true)
        XCTAssertEqual(advert.txt["pp"], "1")
        XCTAssertEqual(advert.txt["v"], String(protocolVersion))
        XCTAssertEqual(PhoneAdvert(txt: advert.txt), advert)
        let closed = PhoneAdvert(phoneID: advert.phoneID)
        XCTAssertNil(closed.txt["pp"], "not pairable while pairing is closed")
        XCTAssertEqual(PhoneAdvert(txt: closed.txt), closed)
    }

    func testRejectsOldRecords() {
        XCTAssertNil(PhoneAdvert(txt: [:]), "protocol 3 phones advertise no ID")
        let id = PairingCrypto.newID()
        XCTAssertEqual(PhoneAdvert(txt: ["id": id])?.protocolVersion, 0)
        XCTAssertEqual(PhoneAdvert(txt: ["id": id, "ps": "abab", "v": "4"])?.pairable, false, "a protocol 4 phone's salt means nothing")
    }

    func testRejectsMalformedIDs() {
        for bad in ["x", "", String(repeating: "a", count: 64), PairingCrypto.newID().uppercased(), String(repeating: "é", count: 32)] {
            XCTAssertNil(PhoneAdvert(txt: ["id": bad, "v": String(protocolVersion), "pp": "1"]), bad)
        }
    }
}

final class GateTests: XCTestCase {
    let macID = "0123456789abcdef0123456789abcdef"
    let exporter = Data(repeating: 5, count: 32)
    let hello = ControlMessage.hello(Hello(deviceName: "Phone", posture: .single, panes: []))
    let input = ControlMessage.input(InputEvent(paneID: 0, kind: .text("rm -rf ~")))
    var pairStart: ControlMessage { .pairStart(PairStart(macID: macID, macName: "Mac", commitment: Data(count: 32))) }

    // MARK: Mac side

    func testMacRefusesEverythingBeforeTLS() {
        var gate = SenderGate(phoneID: "p")
        XCTAssertEqual(gate.receive(input), .close)
        XCTAssertEqual(gate.receive(hello), .close)
    }

    func testMacAcceptsOnlyTheSessionAfterTLS() {
        var gate = SenderGate(phoneID: "p")
        gate.tlsReady()
        XCTAssertTrue(gate.isAuthenticated)
        XCTAssertEqual(gate.receive(hello), .accept)
        XCTAssertEqual(gate.receive(input), .accept)
        XCTAssertEqual(gate.receive(hello), .close, "one hello per connection")
        XCTAssertEqual(gate.receive(.pairReject), .close)
        XCTAssertEqual(gate.receive(.pairConfirm(tag: Data())), .close)
    }

    func testMacActsOnNothingBeforeTheHelloThatConfirmsTheKey() {
        // A just-paired (provisional) key: TLS worked, but the phone hasn't said hello yet.
        for message in [input, .layout(posture: .single, panes: []), .requestKeyframe(paneID: 0)] {
            var gate = SenderGate(phoneID: "p")
            gate.tlsReady()
            XCTAssertEqual(gate.receive(message), .close)
        }
        var gate = SenderGate(phoneID: "p")
        gate.tlsReady()
        XCTAssertEqual(gate.receive(hello), .accept)
        gate.tlsReady()
        XCTAssertEqual(gate.phase, .established, "a late .ready doesn't undo the hello")
        XCTAssertEqual(gate.receive(input), .accept)
    }

    func testMacTakesWindowSwitchingOnlyFromAnEstablishedPhone() {
        let switching: [ControlMessage] = [.requestWindowList, .showWindow(paneID: 0, windowID: 7),
                                           .requestApps, .launchApp(paneID: 0, appID: "com.apple.Safari"),
                                           .closeWindow(windowID: 7), .quitApp(appID: "com.apple.Safari")]
        for message in switching {
            var gate = SenderGate(phoneID: "p")
            gate.tlsReady()
            XCTAssertEqual(gate.receive(message), .close, "before hello")
        }
        var gate = SenderGate(phoneID: "p")
        gate.tlsReady()
        XCTAssertEqual(gate.receive(hello), .accept)
        for message in switching { XCTAssertEqual(gate.receive(message), .accept) }
        // Lists and icons only go Mac → phone.
        XCTAssertEqual(gate.receive(.windowList([])), .close)
        var other = SenderGate(phoneID: "p")
        other.tlsReady()
        _ = other.receive(hello)
        XCTAssertEqual(other.receive(.appIcon(appID: "a", png: Data())), .close)
        var third = SenderGate(phoneID: "p")
        third.tlsReady()
        _ = third.receive(hello)
        XCTAssertEqual(third.receive(.appCatalog([])), .close, "the catalog only goes Mac → phone")
    }

    // MARK: Phone side

    func auth(key: Data, macID: String? = nil, exporter: Data? = nil) -> ControlMessage {
        let id = macID ?? self.macID
        return .auth(Auth(macID: id, macName: "Mac",
                          proof: PairingCrypto.proof(key: key, exporter: exporter ?? self.exporter, macID: id)))
    }

    func testPhoneNeedsAuthFirst() {
        var gate = ReceiverGate()
        XCTAssertEqual(gate.receive(.streamStarted(paneID: 0, title: "x"), exporter: exporter, pairingOpen: true, known: []), .close)
        gate.tlsReady()
        XCTAssertEqual(gate.receive(.streamStarted(paneID: 0, title: "x"), exporter: exporter, pairingOpen: true, known: []), .close)
        var listFirst = ReceiverGate()
        listFirst.tlsReady()
        XCTAssertEqual(listFirst.receive(.windowList([]), exporter: exporter, pairingOpen: true, known: []), .close)
    }

    func testPhoneAcceptsKnownMacWithValidProof() {
        let peer = PairedPeer(id: macID, name: "Old name", key: Data(repeating: 1, count: 32))
        var gate = ReceiverGate()
        gate.tlsReady()
        var renamed = peer
        renamed.name = "Mac"
        XCTAssertEqual(gate.receive(auth(key: peer.key), exporter: exporter, pairingOpen: false, known: [peer]), .known(renamed))
        XCTAssertEqual(gate.macID, macID)
        XCTAssertEqual(gate.receive(.streamStarted(paneID: 0, title: "x"), exporter: exporter, pairingOpen: false, known: [peer]), .accept)
        XCTAssertEqual(gate.receive(.windowList([SharedWindow(id: 1, app: "Safari", appID: "s", title: "")]),
                                    exporter: exporter, pairingOpen: false, known: [peer]), .accept)
        XCTAssertEqual(gate.receive(.appIcon(appID: "s", png: Data()), exporter: exporter, pairingOpen: false, known: [peer]), .accept)
        XCTAssertEqual(gate.receive(.appCatalog([]), exporter: exporter, pairingOpen: false, known: [peer]), .accept)
        XCTAssertEqual(gate.receive(.launchApp(paneID: 0, appID: "x"), exporter: exporter, pairingOpen: false, known: [peer]), .close,
                       "launch requests only go phone → Mac")
        XCTAssertEqual(gate.receive(.quitApp(appID: "x"), exporter: exporter, pairingOpen: false, known: [peer]), .close,
                       "quit requests only go phone → Mac")
        XCTAssertEqual(gate.receive(.showWindow(paneID: 0, windowID: 1), exporter: exporter, pairingOpen: false, known: [peer]), .close,
                       "switching requests only go phone → Mac")
        XCTAssertEqual(gate.receive(hello, exporter: exporter, pairingOpen: false, known: [peer]), .close)
        XCTAssertEqual(gate.receive(pairStart, exporter: exporter, pairingOpen: true, known: [peer]), .close)
    }

    func testPhoneRejectsBadAuth() {
        let peer = PairedPeer(id: macID, name: "Mac", key: Data(repeating: 1, count: 32))
        let cases: [ControlMessage] = [
            auth(key: Data(repeating: 3, count: 32)), // wrong key
            auth(key: peer.key, exporter: Data(count: 32)), // replayed from another connection
            auth(key: peer.key, macID: "ffffffffffffffffffffffffffffffff"), // unknown Mac
            auth(key: peer.key, macID: "short"),
            auth(key: PairingCrypto.publicPairingKey), // the public pairing key isn't a Mac key
        ]
        for message in cases {
            var gate = ReceiverGate()
            gate.tlsReady()
            XCTAssertEqual(gate.receive(message, exporter: exporter, pairingOpen: true, known: [peer]), .close)
            XCTAssertNil(gate.macID)
        }
        var noExporter = ReceiverGate()
        noExporter.tlsReady()
        XCTAssertEqual(noExporter.receive(auth(key: peer.key), exporter: nil, pairingOpen: false, known: [peer]), .close)
    }

    func testPairingOnlyWhileOpenAndNeverBecomesASession() {
        var closed = ReceiverGate()
        closed.tlsReady()
        XCTAssertEqual(closed.receive(pairStart, exporter: exporter, pairingOpen: false, known: []), .close)

        var gate = ReceiverGate()
        gate.tlsReady()
        XCTAssertEqual(gate.receive(pairStart, exporter: exporter, pairingOpen: true, known: []), .startPairing)
        XCTAssertEqual(gate.phase, .pairing)
        XCTAssertNil(gate.macID, "a pairing connection is never authenticated")
        XCTAssertEqual(gate.receive(.streamStarted(paneID: 0, title: "x"), exporter: exporter, pairingOpen: true, known: []), .close)
        XCTAssertEqual(gate.receive(auth(key: Data(count: 32)), exporter: exporter, pairingOpen: true, known: []), .close)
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

/// The real TLS-PSK handshakes over loopback, as the apps use them.
final class TLSPairingTests: XCTestCase {
    private struct Result {
        var clientReady = false
        var clientTLSFailure: OSStatus?
        var serverReady = false
        var serverTLSFailure: OSStatus?
        var clientExporter: Data?
        var serverExporter: Data?
        var clientSuite: UInt16?
        var serverSuite: UInt16?
    }

    private func handshake(server: [PreSharedKey], client: PreSharedKey) throws -> Result {
        let queue = DispatchQueue(label: "test.tls")
        let listener = try NWListener(using: try PeerConnection.parameters(keys: server), on: .any)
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
                    result.serverSuite = peer.negotiatedCipherSuite()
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
        let peer = try PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: port), key: client, queue: queue)
        peer.onState = { [unowned peer] state in
            switch state {
            case .ready:
                result.clientReady = true
                result.clientExporter = peer.exporter()
                result.clientSuite = peer.negotiatedCipherSuite()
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

    static let pairingPSK = PreSharedKey(key: PairingCrypto.publicPairingKey, identity: PairingCrypto.pairingIdentity)

    func testPairingConnectionThenPairingOverItsExporter() throws {
        let macKey = PreSharedKey(key: PairingCrypto.newKey(), identity: "0123456789abcdef0123456789abcdef")
        let r = try handshake(server: [macKey, Self.pairingPSK], client: Self.pairingPSK)
        XCTAssertTrue(r.clientReady)
        XCTAssertTrue(r.serverReady)
        XCTAssertEqual(r.clientExporter?.count, 32)
        XCTAssertEqual(r.clientExporter, r.serverExporter)
        XCTAssertEqual(r.clientSuite, UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))
        XCTAssertEqual(r.serverSuite, UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))

        // Each side binds the pairing to the exporter it sees; honest ends get the same code and key.
        let macID = PairingCrypto.newID(), phoneID = PairingCrypto.newID()
        var mac = PairingSession(macID: macID, macName: "Mac", phoneID: phoneID, channelBinding: try XCTUnwrap(r.clientExporter))
        var phone = PairingSession(phoneID: phoneID, phoneName: "Phone", channelBinding: try XCTUnwrap(r.serverExporter))
        _ = phone.receive(mac.receive(phone.receive(mac.startMessage!)[0])[0])
        XCTAssertNotNil(mac.sas)
        XCTAssertEqual(mac.sas, phone.sas)
        _ = phone.receive(mac.confirm()[0])
        _ = mac.receive(phone.confirm()[0])
        guard case .paired(let a) = mac.phase, case .paired(let b) = phone.phase else { return XCTFail() }
        XCTAssertEqual(a.key, b.key)

        // The derived key then works as a long-term TLS-PSK.
        let reconnect = try handshake(server: [PreSharedKey(key: b.key, identity: macID)],
                                      client: PreSharedKey(key: a.key, identity: macID))
        XCTAssertTrue(reconnect.clientReady)
        XCTAssertTrue(reconnect.serverReady)
    }

    func testPairingPSKIsRefusedWhenThePhoneIsNotOpenToPairing() throws {
        let r = try handshake(server: [PreSharedKey(key: PairingCrypto.newKey(), identity: "aa")], client: Self.pairingPSK)
        XCTAssertFalse(r.clientReady)
        XCTAssertFalse(r.serverReady)
        XCTAssertEqual(r.serverTLSFailure, PeerConnection.unknownIdentityStatus)
    }

    func testWrongLongTermKeyFailsTheHandshakeOnBothSides() throws {
        let r = try handshake(server: [PreSharedKey(key: PairingCrypto.newKey(), identity: "aa")],
                              client: PreSharedKey(key: PairingCrypto.newKey(), identity: "aa"))
        XCTAssertFalse(r.clientReady)
        XCTAssertFalse(r.serverReady)
        XCTAssertNotNil(r.serverTLSFailure)
        XCTAssertNotNil(r.clientTLSFailure)
    }

    func testCipherSuitePinFailsClosed() {
        // Plain PSK (no ECDHE), an RSA suite, and an empty list are all refused before any connection.
        for suites: [UInt16] in [[UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)], [UInt16(TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256)], [],
                                 [UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256), UInt16(TLS_PSK_WITH_CHACHA20_POLY1305_SHA256)]] {
            XCTAssertThrowsError(try PeerConnection.parameters(keys: [Self.pairingPSK], suites: suites), "\(suites)")
        }
        XCTAssertNoThrow(try PeerConnection.parameters(keys: [Self.pairingPSK]))
        XCTAssertTrue(PeerConnection.isAllowedCipherSuite(UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)))
        XCTAssertFalse(PeerConnection.isAllowedCipherSuite(UInt16(TLS_PSK_WITH_CHACHA20_POLY1305_SHA256)))
        XCTAssertFalse(PeerConnection.isAllowedCipherSuite(UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)))
        XCTAssertFalse(PeerConnection.isAllowedCipherSuite(0))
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
        let listener = try NWListener(using: try PeerConnection.parameters(keys: [key]), on: .any)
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
