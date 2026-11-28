import XCTest
@testable import ScreenshareKit

final class WindowSwitcherTests: XCTestCase {
    func testSanitizeCleansAndBoundsTheList() {
        let list = [
            SharedWindow(id: 1, app: "Saf\u{202E}ari\n", appID: "s", title: "Line 1\nLine 2", pane: 0),
            SharedWindow(id: 1, app: "Duplicate", appID: "d", title: ""),
            SharedWindow(id: 2, app: "\u{0007}", appID: "x", title: "", pane: 9),
        ] + (3...200).map { SharedWindow(id: UInt32($0), app: "App", appID: "a", title: "") }
        let clean = WindowSwitcher.sanitize(list)
        XCTAssertEqual(clean.count, WindowSwitcher.maxWindows)
        XCTAssertEqual(clean.map(\.id).prefix(3), [1, 2, 3], "first of repeated IDs kept")
        XCTAssertFalse(clean[0].app.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\n" })
        XCTAssertFalse(clean[0].title.contains("\n"))
        XCTAssertEqual(clean[0].pane, 0)
        XCTAssertEqual(clean[1].app, "Window", "a name that cleans to nothing")
        XCTAssertNil(clean[1].pane, "a pane the phone doesn't have")
    }

    func testLabelAddsTheTitleOnlyWhenAnAppHasSeveralWindows() {
        let safari1 = SharedWindow(id: 1, app: "Safari", appID: "s", title: "Apple")
        let safari2 = SharedWindow(id: 2, app: "Safari", appID: "s", title: "Swift")
        let xcode = SharedWindow(id: 3, app: "Xcode", appID: "x", title: "Screenshare")
        let list = [safari1, safari2, xcode]
        XCTAssertEqual(WindowSwitcher.label(for: safari1, in: list).title, "Apple")
        XCTAssertNil(WindowSwitcher.label(for: xcode, in: list).title)
        let untitled = SharedWindow(id: 4, app: "Safari", appID: "s", title: "")
        XCTAssertNil(WindowSwitcher.label(for: untitled, in: list + [untitled]).title)
    }

    func testShowingMovesTheHighlight() {
        let list = [SharedWindow(id: 1, app: "A", appID: "a", title: "", pane: 0),
                    SharedWindow(id: 2, app: "B", appID: "b", title: ""),
                    SharedWindow(id: 3, app: "C", appID: "c", title: "", pane: 1)]
        let next = WindowSwitcher.showing(2, on: 0, in: list)
        XCTAssertEqual(next.map(\.pane), [nil, 0, 1], "only pane 0 changes")
    }
}
