import XCTest
@testable import ScreenshareKit

final class FramingTests: XCTestCase {
    private let samples: [Packet] = [
        .control(.hello(Hello(deviceName: "Phone", posture: .split, panes: [
            PaneInfo(id: 0, pixelWidth: 1200, pixelHeight: 1800, pointWidth: 400, pointHeight: 600, maxFPS: 120),
        ]))),
        .control(.input(InputEvent(paneID: 1, kind: .pointerDown(x: 0.25, y: 0.75, button: .right)))),
        .control(.input(InputEvent(paneID: 0, kind: .text("héllo 👋")))),
        .control(.requestKeyframe(paneID: 1)),
        .videoFormat(VideoFormat(paneID: 1, codec: .hevc, width: 1200, height: 1800, parameterSets: [
            Data([0x40, 0x01, 0x0c]), Data([0x42, 0x01]), Data([0x44]),
        ])),
        .videoFrame(VideoFrame(paneID: 0, isKeyframe: true, timestampMicros: 1_234_567_890_123, data: Data(repeating: 7, count: 5000))),
        .videoFrame(VideoFrame(paneID: 1, isKeyframe: false, timestampMicros: 0, data: Data())),
    ]

    func testRoundTrip() throws {
        var reader = PacketReader()
        var stream = Data()
        for packet in samples { stream.append(try PacketCoder.encode(packet)) }
        XCTAssertEqual(try reader.append(stream), samples)
    }

    func testByteAtATime() throws {
        var reader = PacketReader()
        var stream = Data()
        for packet in samples { stream.append(try PacketCoder.encode(packet)) }
        var out: [Packet] = []
        for byte in stream { out += try reader.append(Data([byte])) }
        XCTAssertEqual(out, samples)
    }

    func testRejectsHugeLength() {
        var reader = PacketReader()
        XCTAssertThrowsError(try reader.append(Data([0xff, 0xff, 0xff, 0xff, 1])))
    }

    func testRejectsTruncatedBody() {
        var reader = PacketReader()
        // Length 3: type videoFormat, then too few bytes for its header.
        XCTAssertThrowsError(try reader.append(Data([0, 0, 0, 3, 2, 0, 2])))
    }
}

final class LayoutTests: XCTestCase {
    func testFoldedPhoneIsSingle() {
        let layout = PaneLayout.make(width: 390, height: 844, preference: .automatic)
        XCTAssertEqual(layout.posture, .single)
        XCTAssertEqual(layout.frames.count, 1)
    }

    func testUnfoldedSplitsAcrossLongSide() {
        let layout = PaneLayout.make(width: 800, height: 700, preference: .automatic, hingeWidth: 10)
        XCTAssertEqual(layout.posture, .split)
        XCTAssertEqual(layout.frames.map(\.width), [395, 395])
        XCTAssertEqual(layout.frames[1].x, 405)

        let tall = PaneLayout.make(width: 700, height: 800, preference: .automatic)
        XCTAssertEqual(tall.frames.map(\.height), [400, 400])
        XCTAssertEqual(tall.frames[1].y, 400)
    }

    func testSpanFallsBackWhenFolded() {
        XCTAssertEqual(PaneLayout.make(width: 800, height: 700, preference: .span).posture, .span)
        XCTAssertEqual(PaneLayout.make(width: 390, height: 844, preference: .span).posture, .single)
    }

    func testPixelsAreEven() {
        let infos = PaneLayout.make(width: 393, height: 852, preference: .single).paneInfos(scale: 3, maxFPS: 60)
        XCTAssertEqual(infos[0].pixelWidth, 1178)
        XCTAssertEqual(infos[0].pixelHeight, 2556)
    }

    func testAspectFit() {
        let r = StreamTuning.aspectFitRect(content: (100, 50), in: (200, 200))
        XCTAssertEqual(r.x, 0)
        XCTAssertEqual(r.y, 50)
        XCTAssertEqual(r.width, 200)
        XCTAssertEqual(r.height, 100)
    }

    func testBitrateIsClamped() {
        XCTAssertEqual(StreamTuning.bitrate(pixelWidth: 10, pixelHeight: 10, fps: 1), StreamTuning.minBitrate)
        XCTAssertEqual(StreamTuning.bitrate(pixelWidth: 4000, pixelHeight: 4000, fps: 120), StreamTuning.maxBitrate)
    }
}
