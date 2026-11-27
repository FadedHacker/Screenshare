import XCTest
@testable import ScreenshareKit

final class NearbyListTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func id(_ n: Int) -> String { String(format: "%032x", n) }

    private func c(_ name: String, _ id: String?, at seconds: Double = 0) -> NearbyList.Candidate {
        NearbyList.Candidate(name: name, advertisedID: id, firstSeen: t0.addingTimeInterval(seconds))
    }

    private func iso(_ s: String) -> String { "\u{2068}" + s + "\u{2069}" }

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
        let list = NearbyList.build(cs, paired: [:], pinned: [id(10)], limit: 2)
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

    func testSameNameDifferentIDsAreTwoRows() {
        let cs = [c("Same", id(1), at: 3), c("Same", id(2), at: 1)]
        let list = NearbyList.build(cs, paired: [:])
        XCTAssertEqual(Set(list.visible), [0, 1])
        XCTAssertNotEqual(list.rows[0].label, list.rows[1].label)
    }

    // R6-1: a fake with the paired phone's name, seen first, can't hide or pass for it.
    func testSameNameFakeCannotHidePairedPhone() {
        let real = id(0xaaaa), fake = id(0xbbbb)
        let cs = [c("Gage's iPhone", fake, at: 0), c("Gage's iPhone", real, at: 5)]
        let list = NearbyList.build(cs, paired: [real: "Gage's iPhone"])
        XCTAssertEqual(list.visible, [1, 0])
        XCTAssertEqual(list.hiddenCount, 0)
        let (paired, other) = (list.rows[0], list.rows[1])
        XCTAssertTrue(paired.isPaired)
        XCTAssertEqual(paired.key, real)
        XCTAssertEqual(paired.label, iso("Gage's iPhone"))
        XCTAssertFalse(other.isPaired)
        XCTAssertEqual(other.key, fake)
        XCTAssertEqual(other.label, iso("Gage's iPhone") + " · " + fake.prefix(4))
    }

    func testSameNameFakeCannotHideUnpairedPhone() {
        let real = "3fa2" + String(repeating: "1", count: 28), fake = "77c0" + String(repeating: "2", count: 28)
        for order in [[0, 1], [1, 0]] {
            let base = [c("Gage's iPhone", real, at: 0), c("Gage's iPhone", fake, at: 0)]
            let cs = order.map { base[$0] }
            let list = NearbyList.build(cs, paired: [:])
            XCTAssertEqual(list.visible.count, 2)
            XCTAssertEqual(Set(list.rows.map(\.label)), [iso("Gage's iPhone") + " · 3fa2", iso("Gage's iPhone") + " · 77c0"])
            XCTAssertTrue(list.rows.allSatisfy { !$0.isPaired })
        }
    }

    func testSuffixGrowsUntilRowsDiffer() {
        // A fake that copies all but the last digit of the real ID still gets a different label.
        let real = String(repeating: "3", count: 31) + "a", fake = String(repeating: "3", count: 31) + "b"
        let cs = [c("Gage's iPhone", fake, at: 0), c("Gage\u{200B}'s iPHONE ", real, at: 1)]
        let list = NearbyList.build(cs, paired: [:])
        XCTAssertEqual(Set(list.rows.compactMap(\.idSuffix)), [real, fake])
    }

    func testPairedRowsWithLookAlikeNamesGetSuffixes() {
        let cs = [c("My iPhone", id(1)), c("my ｉPhone", id(2)), c("Work", id(3))]
        let list = NearbyList.build(cs, paired: [id(1): "My iPhone", id(2): "my ｉPhone", id(3): "Work"])
        XCTAssertTrue(list.rows.allSatisfy(\.isPaired))
        XCTAssertEqual(list.rows.first { $0.key == id(3) }?.idSuffix, nil)
        XCTAssertNotNil(list.rows.first { $0.key == id(1) }?.idSuffix)
        XCTAssertEqual(Set(list.rows.map(\.label)).count, 3)
    }

    func testPinnedByIDNotName() {
        // Pinning the real phone's ID doesn't pin a fake that has the same name.
        let cs = [c("Gage's iPhone", id(1), at: 0), c("Gage's iPhone", id(2), at: 9)]
            + (0..<5).map { c("Phone \($0)", id($0 + 10), at: Double($0 + 1)) }
        let list = NearbyList.build(cs, paired: [:], pinned: [id(1)], limit: 0)
        XCTAssertEqual(list.visible, [0])
        XCTAssertEqual(list.hiddenCount, 6)
    }

    func testFirstSeenIsPerKey() {
        let a = c("Gage's iPhone", id(1), at: 0)
        XCTAssertNotEqual(a.key, c("Gage's iPhone", id(2)).key)
        XCTAssertEqual(a.key, c("Renamed", id(1)).key)
        XCTAssertEqual(NearbyList.key(advertisedID: nil, name: "Old"), "name:Old")
    }

    func testUniqueKeepsOnePerIDAndEverySameName() {
        let cs = [c("X", id(1), at: 2), c("X", id(2), at: 1), c("Y", id(1), at: 1), c("X", "bad")]
        XCTAssertEqual(NearbyList.unique(cs, paired: [:]), [1, 2])
        XCTAssertEqual(NearbyList.unique(cs, paired: [id(1): "X"]), [0, 1])
    }

    func testReconnectTargetsTheSavedIDNotTheName() {
        let real = id(0xaaaa), fake = id(0xbbbb)
        let paired = [real: "Gage's iPhone"]
        // Fake seen first, with the same name: the reconnect still goes to the paired ID.
        var cs = [c("Gage's iPhone", fake, at: 0), c("Gage's iPhone", real, at: 5)]
        XCTAssertEqual(NearbyList.reconnectTarget(cs, phoneID: real, paired: paired), 1)
        // The real phone is gone: no reconnect, even though a phone with its name is listed.
        cs.removeLast()
        XCTAssertNil(NearbyList.reconnectTarget(cs, phoneID: real, paired: paired))
        // Never to an ID that isn't paired.
        XCTAssertNil(NearbyList.reconnectTarget(cs, phoneID: fake, paired: paired))
        // A fake reusing the paired ID under another name loses to the saved name.
        cs = [c("Fake", real, at: 0), c("Gage's iPhone", real, at: 5)]
        XCTAssertEqual(NearbyList.reconnectTarget(cs, phoneID: real, paired: paired), 1)
    }

    func testLookAlikeKeyAndLabels() {
        XCTAssertEqual(DeviceNaming.lookAlikeKey(" Gage\u{200B}'s ＩＰＨＯＮＥ\t"), DeviceNaming.lookAlikeKey("gage's iphone"))
        XCTAssertNotEqual(DeviceNaming.lookAlikeKey("Gage's iPad"), DeviceNaming.lookAlikeKey("Gage's iPhone"))
        let labels = DeviceNaming.labels([(id: id(0x1234), name: "Mac"), (id: id(0x5678), name: "mac "),
                                          (id: id(9), name: "Studio")])
        XCTAssertEqual(labels[2], iso("Studio"))
        XCTAssertTrue(labels[0].hasPrefix(iso("Mac") + " · "))
        XCTAssertTrue(labels[1].hasPrefix(iso("mac") + " · "))
        XCTAssertNotEqual(labels[0].components(separatedBy: " · ")[1], labels[1].components(separatedBy: " · ")[1])
        XCTAssertEqual(DeviceNaming.groupedID("3fa281c0"), "3fa2 81c0")
        XCTAssertEqual(DeviceNaming.distinctPrefixLength(["abcd1", "abcd2"]), 5)
        XCTAssertEqual(DeviceNaming.distinctPrefixLength([]), 4)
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
