import XCTest
@testable import ScreenshareKit

final class NearbyListTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func id(_ n: Int) -> String { String(format: "%032x", n) }

    private func c(_ name: String, _ id: String?, at seconds: Double = 0) -> NearbyList.Candidate {
        NearbyList.Candidate(name: name, advertisedID: id, firstSeen: t0.addingTimeInterval(seconds))
    }

    private func names(_ list: NearbyList.Listing, _ cs: [NearbyList.Candidate]) -> [String] {
        list.visible.map { cs[$0].name }
    }

    func testPairedFirstThenNewestOthers() {
        let cs = [c("Zed iPhone", id(1), at: 0), c("AAA iPhone", id(2), at: 10), c("Bob", id(3), at: 20),
                  c("Old phone", nil, at: 5)]
        let list = NearbyList.build(cs, paired: [id(1): "Zed iPhone"])
        XCTAssertEqual(names(list, cs), ["Zed iPhone", "Bob", "AAA iPhone", "Old phone"])
        XCTAssertEqual(list.hiddenCount, 0)
    }

    func testCapCountsTheRest() {
        let cs = (0..<9).map { c("Phone \($0)", id($0 + 10), at: Double($0)) }
        let list = NearbyList.build(cs, paired: [:], limit: 5)
        XCTAssertEqual(names(list, cs), ["Phone 8", "Phone 7", "Phone 6", "Phone 5", "Phone 4"])
        XCTAssertEqual(list.hiddenCount, 4)
        XCTAssertEqual(NearbyList.build(cs, paired: [:], limit: 0).visible, [])
    }

    func testPinnedStaysVisibleOutsideTheCap() {
        let cs = (0..<9).map { c("Phone \($0)", id($0 + 10), at: Double($0)) }
        let list = NearbyList.build(cs, paired: [:], pinned: ["Phone 0"], limit: 2)
        XCTAssertEqual(names(list, cs), ["Phone 0", "Phone 8", "Phone 7"])
        XCTAssertEqual(list.hiddenCount, 6)
    }

    func testInvalidIDsDropped() {
        let cs = [c("Upper", "ABCDEF0123456789ABCDEF0123456789"), c("Short", "abc"), c("Empty", ""),
                  c("Long", id(1) + "0"), c("Non-hex", String(repeating: "g", count: 32)),
                  c("Good", id(2)), c("Old", nil)]
        let list = NearbyList.build(cs, paired: [:], limit: 10)
        XCTAssertEqual(Set(names(list, cs)), ["Good", "Old"])
        XCTAssertEqual(list.hiddenCount, 0)
    }

    func testDedupeByIDPrefersSavedNameForPaired() {
        let cs = [c("Fake A", id(1), at: 0), c("My iPhone", id(1), at: 5), c("Fake B", id(1), at: 1)]
        let list = NearbyList.build(cs, paired: [id(1): "My iPhone"])
        XCTAssertEqual(names(list, cs), ["My iPhone"])
        XCTAssertEqual(list.hiddenCount, 0)
    }

    func testDedupeByIDKeepsEarliestForUnpaired() {
        let cs = [c("Later", id(4), at: 9), c("First", id(4), at: 1), c("Other", id(5), at: 2)]
        let list = NearbyList.build(cs, paired: [:])
        XCTAssertEqual(names(list, cs), ["Other", "First"])
    }

    func testDedupeByName() {
        let cs = [c("Same", id(1), at: 3), c("Same", id(2), at: 1)]
        let list = NearbyList.build(cs, paired: [:])
        XCTAssertEqual(list.visible, [1])
    }

    func testFloodOfAThousandAdverts() {
        // The real paired phone sorts last by name and was seen first; 1,000 fakes follow, a third
        // of them with malformed IDs and some reusing the paired phone's ID under other names.
        var cs = [c("zzz My iPhone", id(7), at: 0)]
        for n in 0..<1_000 {
            let advertised: String
            switch n % 3 {
            case 0: advertised = "not-an-id-\(n)"
            case 1: advertised = n % 10 == 1 ? id(7) : id(100_000 + n)
            default: advertised = id(100_000 + n)
            }
            cs.append(c("AAA iPhone \(n)", advertised, at: Double(n + 1)))
        }
        let list = NearbyList.build(cs, paired: [id(7): "zzz My iPhone"], limit: 5)
        XCTAssertEqual(list.visible.count, 6)
        XCTAssertEqual(cs[list.visible[0]].name, "zzz My iPhone")
        XCTAssertFalse(list.visible.dropFirst().contains { cs[$0].advertisedID == id(7) })
        XCTAssertTrue(list.visible.allSatisfy { cs[$0].advertisedID.map(PairingCrypto.isValidID) ?? true })
        // Valid, unique, unpaired IDs: n % 3 == 2 (333) plus n % 3 == 1 not reusing the paired ID (333 - 34).
        XCTAssertEqual(list.hiddenCount, 333 + 299 - 5)
    }
}
