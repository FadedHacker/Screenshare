import XCTest
@testable import ScreenshareKit

final class LinkStateTests: XCTestCase {
    func testLateCloseOfOldConnectionIsIgnored() {
        var link = LinkState()
        let old = link.begin(peer: "Phone")
        link.reset() // user pressed Disconnect
        let new = link.begin(peer: "Phone")
        XCTAssertFalse(link.closed(old), "the old connection's late close must not touch the new one")
        XCTAssertTrue(link.isConnecting)
        XCTAssertTrue(link.established(new, deviceName: "Phone"))
        XCTAssertFalse(link.established(old, deviceName: "Phone"))
        XCTAssertEqual(link.deviceName, "Phone")
        XCTAssertTrue(link.closed(new))
        XCTAssertEqual(link.phase, .idle)
    }

    func testConnectTimesOutOnlyWhileConnecting() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var link = LinkState()
        let token = link.begin(peer: "Phone", now: t0, timeout: 10)
        XCTAssertFalse(link.timedOut(token, now: t0.addingTimeInterval(9)))
        XCTAssertTrue(link.timedOut(token, now: t0.addingTimeInterval(10)))
        XCTAssertEqual(link.phase, .idle)
        XCTAssertFalse(link.isCurrent(token))

        let second = link.begin(peer: "Phone", now: t0, timeout: 10)
        link.established(second, deviceName: "Phone")
        XCTAssertFalse(link.timedOut(second, now: t0.addingTimeInterval(60)), "a connected link never times out")
    }

    func testTimeoutOfStaleAttemptDoesNothing() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var link = LinkState()
        let first = link.begin(peer: "A", now: t0, timeout: 10)
        _ = link.begin(peer: "B", now: t0.addingTimeInterval(8), timeout: 10)
        XCTAssertFalse(link.timedOut(first, now: t0.addingTimeInterval(11)))
        XCTAssertEqual(link.peer, "B")
    }

    func testCancelMakesEveryTokenStale() {
        var link = LinkState()
        let token = link.begin(peer: "Phone")
        link.reset()
        XCTAssertFalse(link.isCurrent(token))
        XCTAssertFalse(link.isCurrent(0))
        XCTAssertNil(link.peer)
    }

    func testBackoffDoublesAndCaps() {
        var b = Backoff(initial: 1, maximum: 5)
        XCTAssertEqual([b.next(), b.next(), b.next(), b.next(), b.next()], [1, 2, 4, 5, 5])
        b.reset()
        XCTAssertEqual(b.next(), 1)
    }

    func testProtocolCompatibility() {
        XCTAssertEqual(ProtocolCompatibility.check(peer: protocolVersion), .compatible)
        XCTAssertEqual(ProtocolCompatibility.check(peer: 2, ours: 3), .peerTooOld(2))
        XCTAssertEqual(ProtocolCompatibility.check(peer: 4, ours: 3), .peerTooNew(4))
    }
}

final class InputSafetyTests: XCTestCase {
    func testHeldButtonsReleaseAll() {
        var held = HeldButtons()
        held.press(.right)
        held.press(.left)
        XCTAssertEqual(held.dragging, .left)
        XCTAssertEqual(held.releaseAll(), [.left, .right])
        XCTAssertTrue(held.isEmpty)
        XCTAssertEqual(held.releaseAll(), [])
    }

    func testHeldButtonsRelease() {
        var held = HeldButtons()
        held.press(.left)
        XCTAssertTrue(held.release(.left))
        XCTAssertFalse(held.release(.left))
        XCTAssertNil(held.dragging)
    }

    func testSanitizeClampsAndRejects() {
        XCTAssertEqual(InputSanitizer.sanitize(.pointerMove(x: -1, y: 2)), .pointerMove(x: 0, y: 1))
        XCTAssertNil(InputSanitizer.sanitize(.pointerDown(x: .nan, y: 0, button: .left)))
        XCTAssertNil(InputSanitizer.sanitize(.scroll(dx: .infinity, dy: 0)))
        XCTAssertEqual(InputSanitizer.sanitize(.scroll(dx: 1e12, dy: -1e12)),
                       .scroll(dx: InputSanitizer.maxDelta, dy: -InputSanitizer.maxDelta))
        XCTAssertEqual(InputSanitizer.sanitize(.scroll(dx: 1, dy: 2, x: 0.5, y: 9)), .scroll(dx: 1, dy: 2, x: 0.5, y: 1))
        XCTAssertEqual(InputSanitizer.sanitize(.scroll(dx: 1, dy: 2, x: .nan, y: 0)), .scroll(dx: 1, dy: 2))
        XCTAssertNil(InputSanitizer.sanitize(.pointerDelta(dx: .nan, dy: 0)))
        XCTAssertNil(InputSanitizer.sanitize(.keyPress(key: "F13", modifiers: [])))
        XCTAssertEqual(InputSanitizer.sanitize(.keyPress(key: "c", modifiers: [.command, .command])),
                       .keyPress(key: "c", modifiers: [.command]))
        XCTAssertEqual(InputSanitizer.sanitize(.text(String(repeating: "a", count: 5000))),
                       .text(String(repeating: "a", count: InputSanitizer.maxTextLength)))
        XCTAssertNil(InputSanitizer.sanitize(.text("")))
    }

    func testInt32NeverTraps() {
        XCTAssertEqual(InputSanitizer.int32(.nan), 0)
        XCTAssertEqual(InputSanitizer.int32(.infinity), 0)
        XCTAssertEqual(InputSanitizer.int32(1e300), Int32.max)
        XCTAssertEqual(InputSanitizer.int32(-1e300), Int32.min)
        XCTAssertEqual(InputSanitizer.int32(2.6), 3)
    }

    func testValidPanes() {
        let good = PaneInfo(id: 0, pixelWidth: 1200, pixelHeight: 1800, pointWidth: 400, pointHeight: 600, maxFPS: 120)
        var dup = good
        dup.pixelWidth = 10
        var badID = good
        badID.id = 300
        var huge = good
        huge.id = 1
        huge.pixelWidth = 100_000
        var nanPoints = good
        nanPoints.id = 1
        nanPoints.pointWidth = .nan
        XCTAssertEqual(InputSanitizer.validPanes([good, dup, badID, huge, nanPoints]), [good])
    }

    func testEncodingOutOfRangeValuesThrowsInsteadOfTrapping() {
        XCTAssertThrowsError(try PacketCoder.encode(.videoFrame(VideoFrame(paneID: 300, isKeyframe: true, timestampMicros: 0, data: Data()))))
        XCTAssertThrowsError(try PacketCoder.encode(.videoFormat(VideoFormat(paneID: 0, codec: .hevc, width: 70_000, height: 10, parameterSets: []))))
        XCTAssertThrowsError(try PacketCoder.encode(.videoFormat(VideoFormat(paneID: -1, codec: .hevc, width: 10, height: 10, parameterSets: []))))
    }

    func testScrollWithoutPositionDecodesFromOlderJSON() throws {
        let json = Data(#"{"scroll":{"dx":1,"dy":2}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(InputKind.self, from: json), .scroll(dx: 1, dy: 2))
    }
}

final class AssignmentTests: XCTestCase {
    func testUnchangedPanesKeepTheirWindows() {
        XCTAssertEqual(Assignments.carry([0: 10, 1: 20], to: [0, 1]), [0: 10, 1: 20])
    }

    func testFoldingKeepsTheFirstWindow() {
        XCTAssertEqual(Assignments.carry([0: 10, 1: 20], to: [0]), [0: 10])
        XCTAssertEqual(Assignments.carry([1: 20], to: [0]), [0: 20])
    }

    func testUnfoldingKeepsTheWindowOnItsPane() {
        XCTAssertEqual(Assignments.carry([0: 10], to: [0, 1]), [0: 10])
    }

    func testClosedWindowsAreDropped() {
        XCTAssertEqual(Assignments.carry([0: 10, 1: 20], to: [0, 1], existing: [20]), [1: 20])
        XCTAssertEqual(Assignments.carry([0: 10, 1: 20], to: [0], existing: [20]), [0: 20])
        XCTAssertEqual(Assignments.carry([0: 10], to: [0], existing: []), [:])
    }

    func testNoPanesNoAssignments() {
        XCTAssertEqual(Assignments.carry([0: 10], to: []), [:])
    }
}

final class StreamLifecycleTests: XCTestCase {
    func testStopDuringStartIsReported() {
        var life = StreamLifecycle()
        XCTAssertTrue(life.beginStart())
        XCTAssertEqual(life.stop(), .starting)
        XCTAssertFalse(life.finishStart(), "the capture that just started must be torn down")
        XCTAssertTrue(life.isStopped)
    }

    func testNormalStartThenStop() {
        var life = StreamLifecycle()
        XCTAssertTrue(life.beginStart())
        XCTAssertTrue(life.finishStart())
        XCTAssertEqual(life.stop(), .running)
        XCTAssertFalse(life.beginStart(), "a stopped stream never starts again")
    }

    func testStopBeforeStart() {
        var life = StreamLifecycle()
        life.stop()
        XCTAssertFalse(life.beginStart())
    }
}

final class TuningAndNamingTests: XCTestCase {
    func testWindowSizeGivesOneToOnePixels() {
        let pane = PaneInfo(id: 0, pixelWidth: 1200, pixelHeight: 1800, pointWidth: 400, pointHeight: 600, maxFPS: 120)
        let size = StreamTuning.windowSize(for: pane, textScale: 1, hostScale: 2)
        XCTAssertEqual(size.width, 600)
        XCTAssertEqual(size.height, 900)
        let bigger = StreamTuning.windowSize(for: pane, textScale: 1.5, hostScale: 2)
        XCTAssertEqual(bigger.width, 400)
        let fallback = StreamTuning.windowSize(for: pane, textScale: .nan, hostScale: 0)
        XCTAssertEqual(fallback.width, 600)
    }

    func testDefaultNameAvoidsGenericModelName() {
        XCTAssertEqual(DeviceNaming.defaultName(systemName: "iPhone", model: "iPhone", suffix: "7KQ2"), "iPhone 7KQ2")
        XCTAssertEqual(DeviceNaming.defaultName(systemName: "Gage's Duo", model: "iPhone", suffix: "7KQ2"), "Gage's Duo")
        XCTAssertEqual(DeviceNaming.defaultName(systemName: "  ", model: "iPad", suffix: "AB"), "iPad AB")
    }

    func testCleanFitsBonjour() {
        XCTAssertNil(DeviceNaming.clean("   \n"))
        XCTAssertEqual(DeviceNaming.clean("  My Phone \n"), "My Phone")
        let long = String(repeating: "é", count: 60) // 120 bytes
        let cleaned = DeviceNaming.clean(long)
        XCTAssertLessThanOrEqual(cleaned?.utf8.count ?? 0, DeviceNaming.maxBytes)
        XCTAssertEqual(DeviceNaming.randomSuffix().count, 4)
    }
}

#if canImport(Network)
import Network

final class PeerConnectionTests: XCTestCase {
    static let key = PreSharedKey(key: Data(repeating: 7, count: 32), identity: "0123456789abcdef0123456789abcdef")

    func testLoopbackHelloThenClose() throws {
        let queue = DispatchQueue(label: "test.net")
        let listener = try NWListener(using: try PeerConnection.parameters(keys: [Self.key]), on: .any)
        let ready = expectation(description: "listener ready")
        let gotHello = expectation(description: "server got hello")
        let serverClosed = expectation(description: "server saw close")
        var server: PeerConnection?
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { nw in
            let peer = PeerConnection(connection: nw, queue: queue)
            peer.onPacket = { packet in
                if case .control(.hello(let hello)) = packet, hello.deviceName == "Test" { gotHello.fulfill() }
            }
            peer.onState = { if $0 == .closed { serverClosed.fulfill() } }
            server = peer
            peer.start()
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)

        let client = try PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: port), key: Self.key, queue: queue)
        client.onState = { state in
            if state == .ready {
                client.send(.control(.hello(Hello(deviceName: "Test", posture: .single, panes: []))))
            }
        }
        client.start()
        wait(for: [gotHello], timeout: 5)
        queue.sync { client.close() }
        wait(for: [serverClosed], timeout: 5)
        listener.cancel()
        _ = server
    }

    func testRefusedConnectEndsInsteadOfWaitingForever() throws {
        // Find a free port, then close it so nothing listens there.
        let queue = DispatchQueue(label: "test.net2")
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "listener ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        listener.cancel()

        let closed = expectation(description: "closed")
        let client = try PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: port), key: Self.key, queue: queue)
        client.onState = { if $0 == .closed { closed.fulfill() } }
        client.start()
        wait(for: [closed], timeout: 8)
    }

    func testFatalWaits() {
        XCTAssertTrue(PeerConnection.isFatalWait(.posix(.ECONNREFUSED)))
        XCTAssertTrue(PeerConnection.isFatalWait(.dns(-65570)))
        XCTAssertTrue(PeerConnection.isFatalWait(.tls(-9820)))
        XCTAssertFalse(PeerConnection.isFatalWait(.posix(.ENETUNREACH)))
    }
}
#endif
