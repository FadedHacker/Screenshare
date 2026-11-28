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
        .control(.windowList([
            SharedWindow(id: 42, app: "Safari", appID: "com.apple.Safari", title: "Apple", pane: 0),
            SharedWindow(id: 7, app: "Xcode", appID: "com.apple.dt.Xcode", title: ""),
        ])),
        .control(.appIcon(appID: "com.apple.Safari", png: Data([0x89, 0x50, 0x4e, 0x47]))),
        .control(.requestWindowList),
        .control(.requestApps),
        .control(.closeWindow(windowID: 42)),
        .control(.quitApp(appID: "com.apple.Safari")),
        .control(.appCatalog([LaunchableApp(appID: "com.apple.Safari", name: "Safari")])),
        .control(.launchApp(paneID: 0, appID: "com.apple.Safari")),
        .control(.showWindow(paneID: 0, windowID: 4_000_000_000)),
        .control(.input(InputEvent(paneID: 0, kind: .keyPress(key: "c", modifiers: [.command, .shift])))),
        .control(.input(InputEvent(paneID: 0, kind: .pointerDelta(dx: -3.5, dy: 2)))),
        .control(.input(InputEvent(paneID: 0, kind: .button(.left, down: true)))),
        .control(.input(InputEvent(paneID: 1, kind: .scroll(dx: 1.5, dy: -4, x: 0.25, y: 0.5)))),
        .control(.input(InputEvent(paneID: 0, kind: .scroll(dx: 0, dy: 3)))),
        .control(.layout(posture: .laptop, panes: [
            PaneInfo(id: 0, pixelWidth: 2000, pixelHeight: 1000, pointWidth: 800, pointHeight: 400, maxFPS: 60, fill: true),
        ])),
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

    func testUnauthenticatedLimitRejectsBigPacketsAsSoonAsTheLengthIsRead() throws {
        var reader = PacketReader(limit: maxUnauthenticatedPacketSize)
        let big = try PacketCoder.encode(.videoFrame(VideoFrame(paneID: 0, isKeyframe: true, timestampMicros: 0,
                                                                data: Data(count: maxUnauthenticatedPacketSize))))
        XCTAssertThrowsError(try reader.append(big.prefix(4)), "the header alone is enough to refuse it")
        var small = PacketReader(limit: maxUnauthenticatedPacketSize)
        XCTAssertEqual(try small.append(try PacketCoder.encode(samples[0])), [samples[0]])
        // Raising the limit (once authenticated) lets video through; it can never pass maxPacketSize.
        small.limit = maxPacketSize
        XCTAssertEqual(try small.append(big).count, 1)
        XCTAssertEqual(PacketReader(limit: .max).limit, maxPacketSize)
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

    func testLaptopPutsKeyboardBelowTheFold() throws {
        let layout = PaneLayout.make(width: 800, height: 700, preference: .laptop, hingeWidth: 10)
        XCTAssertEqual(layout.posture, .laptop)
        XCTAssertEqual(layout.frames.count, 1)
        XCTAssertEqual(layout.frames[0].height, 345)
        // The app bar sits right below the fold and comes out of the keyboard's half.
        let bar = try XCTUnwrap(layout.appBar)
        XCTAssertEqual(bar.y, 355)
        XCTAssertEqual(bar.height, 345 * PaneLayout.appBarShare, accuracy: 0.001)
        XCTAssertEqual(layout.keyboard?.y ?? 0, 355 + bar.height, accuracy: 0.001)
        XCTAssertEqual(layout.keyboard?.height ?? 0, 345 - bar.height, accuracy: 0.001)
        XCTAssertNil(PaneLayout.make(width: 800, height: 700, preference: .split).keyboard)
        XCTAssertNil(PaneLayout.make(width: 800, height: 700, preference: .split).appBar)
    }

    func testTypingLayoutFillsTheGapWithTheAppBar() throws {
        // A keyboard covering the bottom 40%: the window keeps the top half and the bar reaches the keyboard.
        let typing = PaneLayout.typing(width: 700, height: 1000, keyboardHeight: 400)
        XCTAssertEqual(typing.frames.count, 1, "one window while typing")
        XCTAssertEqual(typing.frames[0].height, 500)
        XCTAssertNil(typing.keyboard)
        let bar = try XCTUnwrap(typing.appBar)
        XCTAssertEqual(bar.y, 500)
        XCTAssertEqual(bar.y + bar.height, 600, "bar ends where the keyboard starts")

        // A keyboard taller than half the screen: the window gives way so the bar still fits.
        let tall = PaneLayout.typing(width: 700, height: 600, keyboardHeight: 400)
        XCTAssertEqual(tall.frames[0].height, 200 - PaneLayout.appBarHeight.lowerBound)
        XCTAssertEqual(try XCTUnwrap(tall.appBar).height, PaneLayout.appBarHeight.lowerBound)

        // No keyboard height yet (or a hardware keyboard): the bar takes the bottom half.
        XCTAssertEqual(try XCTUnwrap(PaneLayout.typing(width: 700, height: 1000, keyboardHeight: 0).appBar).height, 500)
        XCTAssertEqual(PaneLayout.typing(width: 700, height: 1000, keyboardHeight: .nan).frames[0].height, 500)
    }

    func testAppBarHeightStaysUsable() throws {
        // Big screens cap it, small ones get at least the minimum, and it never eats the keyboard.
        XCTAssertEqual(try XCTUnwrap(PaneLayout.make(width: 900, height: 2000, preference: .laptop).appBar).height,
                       PaneLayout.appBarHeight.upperBound)
        // (Laptop needs a 600-point short side, so a wide hinge gap stands in for a short half.)
        XCTAssertEqual(try XCTUnwrap(PaneLayout.make(width: 700, height: 600, preference: .laptop, hingeWidth: 100).appBar).height,
                       PaneLayout.appBarHeight.lowerBound)
        XCTAssertEqual(try XCTUnwrap(PaneLayout.make(width: 700, height: 600, preference: .laptop, hingeWidth: 540).appBar).height, 10)
    }

    func testLaptopFallsBackToOneWindowOnTheCoverScreen() {
        // Folded: a narrow cover screen gets one full-screen window, no keyboard or app bar.
        let folded = PaneLayout.make(width: 390, height: 844, preference: .laptop)
        XCTAssertEqual(folded.posture, .single)
        XCTAssertEqual(folded.frames, [PaneFrame(id: 0, x: 0, y: 0, width: 390, height: 844)])
        XCTAssertNil(folded.keyboard)
        XCTAssertNil(folded.appBar)
        // Opened again: back to laptop.
        XCTAssertEqual(PaneLayout.make(width: 700, height: 1000, preference: .laptop).posture, .laptop)
    }

    func testCenterCrop() {
        let wide = StreamTuning.centerCrop(content: (200, 100), aspect: 1)
        XCTAssertEqual(wide.x, 50)
        XCTAssertEqual(wide.width, 100)
        let tall = StreamTuning.centerCrop(content: (100, 300), aspect: 0.5)
        XCTAssertEqual(tall.y, 50)
        XCTAssertEqual(tall.height, 200)
    }

    func testKeyNamesHaveNoDuplicates() {
        let all = KeyNames.named + KeyNames.characters
        XCTAssertEqual(Set(all).count, all.count)
        XCTAssertTrue(KeyNames.characters.contains("\\"))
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
