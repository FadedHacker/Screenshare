import XCTest
@testable import ScreenshareKit

/// R7-1 / R7-2: every attacker-controlled name goes through `DeviceNaming.clean`, is isolated when
/// it's put into other text, and can't imitate the ID suffix or the "Paired" badge.
final class NameSanitizerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func id(_ n: Int) -> String { String(format: "%032x", n) }
    private func c(_ name: String, _ id: String?) -> NearbyList.Candidate {
        NearbyList.Candidate(name: name, advertisedID: id, firstSeen: t0)
    }
    private func iso(_ s: String) -> String { "\u{2068}" + s + "\u{2069}" }

    /// No Cc, Cf, Zl or Zp scalar, no newline, no separator look-alike, single spaces, NFC.
    private func assertClean(_ s: String?, file: StaticString = #filePath, line: UInt = #line) {
        guard let s else { return }
        for scalar in s.unicodeScalars {
            let category = scalar.properties.generalCategory
            // ZWNJ/ZWJ and emoji tags are the only format characters `clean` keeps (R8-2).
            let joinerOrTag = scalar.value == 0x200C || scalar.value == 0x200D || (0xE0020...0xE007F).contains(scalar.value)
            XCTAssertFalse([.control, .format, .lineSeparator, .paragraphSeparator].contains(category) && !joinerOrTag,
                           "U+\(String(scalar.value, radix: 16, uppercase: true)) kept", file: file, line: line)
            XCTAssertFalse(CharacterSet.newlines.contains(scalar), file: file, line: line)
            XCTAssertFalse(DeviceNaming.separatorLookAlikes.contains(scalar), file: file, line: line)
        }
        XCTAssertFalse(s.contains("  "), file: file, line: line)
        XCTAssertEqual(s, s.precomposedStringWithCanonicalMapping, file: file, line: line)
        XCTAssertEqual(s, s.trimmingCharacters(in: .whitespaces), file: file, line: line)
    }

    func testStripsC0AndC1Controls() {
        XCTAssertEqual(DeviceNaming.clean("Gage\u{7}'s\u{0} iPhone\u{1B}[31m"), "Gage's iPhone[31m")
        XCTAssertEqual(DeviceNaming.clean("A\u{85}B\u{9F}C\u{7F}"), "A BC")
        XCTAssertEqual(DeviceNaming.clean("Tab\there"), "Tab here")
        assertClean(DeviceNaming.clean("x\u{1}\u{2}\u{3}\u{8}y"))
    }

    func testStripsBidiControls() {
        for scalar in ["\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}", // LRE RLE PDF LRO RLO
                       "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",              // LRI RLI FSI PDI
                       "\u{200E}", "\u{200F}", "\u{061C}"] {                         // LRM RLM ALM
            XCTAssertEqual(DeviceNaming.clean("Gage's iPhone \(scalar)x"), "Gage's iPhone x")
        }
    }

    func testStripsZeroWidthAndOtherFormatCharacters() {
        for scalar in ["\u{200B}", "\u{2060}", "\u{FEFF}", "\u{00AD}", "\u{180E}",
                       "\u{E0041}", "\u{FFF9}"] {
            XCTAssertEqual(DeviceNaming.clean("Ga\(scalar)ge"), "Gage")
        }
        // ZWNJ/ZWJ between two letters are kept (R8-2); next to a removed character they aren't.
        XCTAssertEqual(DeviceNaming.clean("Ga\u{200C}ge"), "Ga\u{200C}ge")
        XCTAssertEqual(DeviceNaming.clean("Ga\u{200B}\u{200D}ge"), "Gage")
    }

    func testLineAndParagraphSeparatorsAnywhere() {
        XCTAssertEqual(DeviceNaming.clean("Line1\u{2028}Line2\u{2029}Line3\u{7}"), "Line1 Line2 Line3")
        XCTAssertEqual(DeviceNaming.clean("a\nb\r\nc\u{0B}d\u{0C}e"), "a b c d e")
        XCTAssertNil(DeviceNaming.clean("\u{2028}\u{2029}\n \u{202E}"))
    }

    func testCollapsesWhitespace() {
        XCTAssertEqual(DeviceNaming.clean("  Gage's \u{3000}\u{A0}\u{2003}  iPhone  "), "Gage's iPhone")
    }

    func testNFCNormalizes() {
        let decomposed = "Re\u{301}my"
        XCTAssertEqual(DeviceNaming.clean(decomposed), "R\u{E9}my")
        XCTAssertEqual(DeviceNaming.clean(decomposed)?.unicodeScalars.count, 4)
    }

    func testTruncatesByGraphemes() {
        let long = String(repeating: "a", count: 100)
        XCTAssertEqual(DeviceNaming.clean(long)?.count, DeviceNaming.maxGraphemes)
        // Flags and ZWJ-free emoji: whole clusters only, and the Bonjour byte limit still holds.
        let flags = String(repeating: "🇳🇴", count: 30)
        let cut = DeviceNaming.clean(flags)!
        XCTAssertLessThanOrEqual(cut.utf8.count, DeviceNaming.maxBytes)
        XCTAssertTrue(cut.allSatisfy { $0 == "🇳🇴" })
        // Combining marks stay with their letter.
        let marks = String(repeating: "e\u{301}\u{316}", count: 50)
        XCTAssertTrue(DeviceNaming.clean(marks)!.allSatisfy { $0.unicodeScalars.count == 2 })
    }

    func testIdempotent() {
        for raw in ["Gage\u{202E}'s · iPhone\u{2028}", "  a  b ", String(repeating: "é", count: 80), "x\u{7}Paired"] {
            let once = DeviceNaming.clean(raw)
            XCTAssertEqual(once.flatMap(DeviceNaming.clean), once)
            assertClean(once)
        }
    }

    func testSeparatorAndLookAlikesRemoved() {
        for dot in ["\u{00B7}", "\u{0387}", "\u{2022}", "\u{2027}", "\u{2219}", "\u{22C5}", "\u{30FB}", "\u{FF65}"] {
            XCTAssertEqual(DeviceNaming.clean("Gage's iPhone \(dot) aaaa"), "Gage's iPhone aaaa")
        }
    }

    func testIsolateWrapping() {
        XCTAssertEqual(DeviceNaming.isolated("שלום"), "\u{2068}שלום\u{2069}")
        XCTAssertEqual(DeviceNaming.display("  Gage\u{202E} ", fallback: "x"), iso("Gage"))
        XCTAssertEqual(DeviceNaming.display("\u{202E}\u{2028}", fallback: "The phone"), iso("The phone"))
        XCTAssertEqual(DeviceNaming.display(nil, fallback: "your Mac"), iso("your Mac"))
        // A legitimate RTL name is kept, but isolated, so the suffix after it stays in place.
        let row = NearbyList.build([c("אייפון", id(0x3fa2) + "")], paired: [:]).rows[0]
        XCTAssertEqual(row.name, "אייפון")
        XCTAssertTrue(row.label.hasPrefix(iso("אייפון") + " · "))
    }

    // R7-1 repro: RLO / LRI / U+2028 / BEL in an advert never reach the row name or label.
    func testAdvertNamesAreSanitized() {
        let cs = [c("Gage's iPhone \u{202E}", id(1)), c("Line1\u{2028}Line2\u{7}", id(2)), c("\u{2066}x\u{2069}", id(3)),
                  c("\u{202E}\u{200B}", id(4))]
        let rows = NearbyList.build(cs, paired: [:]).rows
        let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
        XCTAssertEqual(byKey[id(1)]?.name, "Gage's iPhone")
        XCTAssertEqual(byKey[id(2)]?.name, "Line1 Line2")
        XCTAssertEqual(byKey[id(3)]?.name, "x")
        XCTAssertEqual(byKey[id(4)]?.name, NearbyList.unnamed)
        for row in rows {
            assertClean(row.name)
            // The label's only format characters are the one FSI…PDI pair around the name.
            let formats = row.label.unicodeScalars.filter { $0.properties.generalCategory == .format }
            XCTAssertEqual(formats.map(\.value), [0x2068, 0x2069])
            XCTAssertFalse(row.label.unicodeScalars.contains { $0 == "\u{2028}" || $0 == "\u{7}" || $0 == "\u{202E}" })
        }
    }

    func testRLOBeforeSuffixCannotReorderIt() {
        let fake = "cccc" + String(repeating: "0", count: 28)
        let row = NearbyList.build([c("Gage's iPhone \u{202E}aaaa", fake)], paired: [:]).rows[0]
        XCTAssertEqual(row.label, iso("Gage's iPhone aaaa") + " · cccc")
        XCTAssertFalse(row.label.unicodeScalars.contains("\u{202E}"))
        // Even a saved name with an override (from before this fix) is cleaned.
        let paired = NearbyList.build([c("x", fake)], paired: [fake: "Gage\u{202E}enohPi"]).rows[0]
        XCTAssertEqual(paired.name, "GageenohPi")
    }

    // R7-2: a name can't imitate the suffix.
    func testFakeSuffixInNameIsNotASuffix() {
        let real = "aaaa" + String(repeating: "1", count: 28), fake = "cccc" + String(repeating: "2", count: 28)
        let cs = [c("Gage's iPhone · aaaa", fake), c("Gage's iPhone", real)]
        let rows = NearbyList.build(cs, paired: [:]).rows
        let fakeRow = rows.first { $0.key == fake }!
        XCTAssertEqual(fakeRow.label.filter { $0 == "·" }.count, 1)
        XCTAssertTrue(fakeRow.label.hasSuffix(" · cccc"))
        XCTAssertEqual(fakeRow.label, iso("Gage's iPhone aaaa") + " · cccc")
        for dot in ["\u{2022}", "\u{30FB}", "\u{FF65}", "\u{22C5}"] {
            let r = NearbyList.build([c("Gage's iPhone \(dot) aaaa", fake)], paired: [:]).rows[0]
            XCTAssertEqual(r.label.unicodeScalars.filter { DeviceNaming.separatorLookAlikes.contains($0) }.count, 1)
            XCTAssertTrue(r.label.hasSuffix(" · cccc"))
        }
    }

    // R7-2: a name can't imitate the badge.
    func testFakeBadgeInName() {
        let fake = id(0xcccc), real = id(0xaaaa)
        let rows = NearbyList.build([c("Gage's iPhone Paired", fake)], paired: [:]).rows
        XCTAssertFalse(rows[0].isPaired)
        XCTAssertNotNil(rows[0].idSuffix)
        XCTAssertTrue(rows[0].accessibilityValue.hasPrefix("not paired, ID "))
        // A *paired* phone whose saved name ends with "Paired" (any case/width) gets the ID suffix too.
        for name in ["Paired", "Gage's iPhone PAIRED", "x ｐａｉｒｅｄ", "Gage paired\u{200B}"] {
            let row = NearbyList.build([c(name, real)], paired: [real: name]).rows[0]
            XCTAssertTrue(row.isPaired)
            XCTAssertNotNil(row.idSuffix, name)
        }
        XCTAssertNil(NearbyList.build([c("Gage", real)], paired: [real: "Gage"]).rows[0].idSuffix)
        XCTAssertFalse(DeviceNaming.imitatesBadge("Unpaired phone"))
        XCTAssertTrue(DeviceNaming.imitatesBadge("Unpaired"))
        // The phone's Mac labels follow the same rule.
        let labels = DeviceNaming.labels([(id: id(0x1234), name: "Studio Paired"), (id: id(9), name: "Studio")])
        XCTAssertEqual(labels[0], iso("Studio Paired") + " · 0000")
        XCTAssertEqual(labels[1], iso("Studio"))
    }

    func testAccessibilityLabelStructure() {
        let real = id(0xaaaa), fake = "3fa2" + String(repeating: "0", count: 28)
        let rows = NearbyList.build([c("Gage's iPhone · aaaa", fake), c("Gage's iPhone", real)],
                                   paired: [real: "Gage's iPhone"]).rows
        let pairedRow = rows.first { $0.isPaired }!, fakeRow = rows.first { !$0.isPaired }!
        // The name is the label, alone; the state and ID are a separate value.
        XCTAssertEqual(pairedRow.accessibilityName, iso("Gage's iPhone"))
        XCTAssertEqual(pairedRow.accessibilityValue, "paired")
        XCTAssertEqual(fakeRow.accessibilityName, iso("Gage's iPhone aaaa"))
        XCTAssertEqual(fakeRow.accessibilityValue, "not paired, ID 3 f a 2")
        for row in rows {
            XCTAssertFalse(row.accessibilityName.contains("·"))
            XCTAssertFalse(row.accessibilityName.lowercased().contains("id "))
            if let suffix = row.idSuffix { XCTAssertFalse(row.accessibilityName.contains(suffix)) }
        }
        // A paired row whose name ends "Paired" says "paired, ID …", never just the name.
        let tricky = NearbyList.build([c("Phone Paired", real)], paired: [real: "Phone Paired"]).rows[0]
        XCTAssertEqual(tricky.accessibilityName, iso("Phone Paired"))
        XCTAssertTrue(tricky.accessibilityValue.hasPrefix("paired, ID "))
        XCTAssertEqual(DeviceNaming.spoken("3fa2"), "3 f a 2")
    }

    // MARK: - R8-2: joiners and emoji tag sequences in real names

    private let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"          // 👨‍👩‍👧
    private let scotland = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"

    func testFamilyEmojiKeepsZWJ() {
        XCTAssertEqual(DeviceNaming.clean("\(family) iPhone"), "\(family) iPhone")
        XCTAssertEqual(DeviceNaming.clean("\(family) iPhone")?.first.map(String.init), family)
        // Heart on fire: VS16 before the ZWJ is a visible neighbour too.
        let heartOnFire = "\u{2764}\u{FE0F}\u{200D}\u{1F525}"
        XCTAssertEqual(DeviceNaming.clean(heartOnFire), heartOnFire)
    }

    func testScotlandFlagKeepsTagSequence() {
        XCTAssertEqual(DeviceNaming.clean("\(scotland) phone"), "\(scotland) phone")
        XCTAssertEqual(DeviceNaming.clean("\(scotland) phone")?.count, 7)
        // Pirate flag (black flag + ZWJ + skull and crossbones) is fine too.
        let pirate = "\u{1F3F4}\u{200D}\u{2620}\u{FE0F}"
        XCTAssertEqual(DeviceNaming.clean(pirate), pirate)
    }

    func testPersianNameKeepsZWNJ() {
        let persian = "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}"   // می‌خواهم
        XCTAssertEqual(DeviceNaming.clean(persian), persian)
        XCTAssertEqual(DeviceNaming.clean("\(persian) iPhone"), "\(persian) iPhone")
        // Devanagari: ZWJ/ZWNJ after a virama select a half form; kept between the two letters.
        let hindi = "\u{0915}\u{094D}\u{200D}\u{0937}"
        XCTAssertEqual(DeviceNaming.clean(hindi), hindi)
    }

    func testStrayJoinersRemoved() {
        for zw in ["\u{200D}", "\u{200C}"] {
            XCTAssertEqual(DeviceNaming.clean("\(zw)Gage"), "Gage")                 // start
            XCTAssertEqual(DeviceNaming.clean("Gage\(zw)"), "Gage")                 // end
            XCTAssertEqual(DeviceNaming.clean("Ga\(zw)\(zw)ge"), "Gage")            // doubled
            XCTAssertEqual(DeviceNaming.clean("Gage \(zw)Phone"), "Gage Phone")     // next to a space
            XCTAssertEqual(DeviceNaming.clean("Gage\(zw) Phone"), "Gage Phone")
            XCTAssertEqual(DeviceNaming.clean("Gage\(zw)\u{00B7}Phone"), "Gage Phone") // next to a ·
            XCTAssertEqual(DeviceNaming.clean("Ga\u{202E}\(zw)ge"), "Gage")         // next to a removed bidi
            XCTAssertNil(DeviceNaming.clean(zw))
            XCTAssertNil(DeviceNaming.clean("\(zw) \(zw)"))
        }
        XCTAssertEqual(DeviceNaming.clean("\u{200D}\(family)\u{200D}"), family)
        // ZWJ next to FSI/RLO still can't smuggle a bidi control through.
        XCTAssertEqual(DeviceNaming.clean("a\u{200D}\u{2068}b"), "ab")
    }

    func testLoneTagCharactersRemoved() {
        XCTAssertEqual(DeviceNaming.clean("Ga\u{E0041}ge"), "Gage")
        XCTAssertEqual(DeviceNaming.clean("Gage\u{E007F}"), "Gage")                  // cancel alone
        XCTAssertEqual(DeviceNaming.clean("\u{E0067}\u{E0062}\u{E007F}x"), "x")      // no black-flag base
        XCTAssertEqual(DeviceNaming.clean("\u{1F3F4}\u{E0067}\u{E0062}"), "\u{1F3F4}") // no cancel
        XCTAssertEqual(DeviceNaming.clean("\u{1F3F4}\u{E007F}"), "\u{1F3F4}")         // no tag spec
        XCTAssertEqual(DeviceNaming.clean("A\u{1F3F4}\u{E0067}x\u{E007F}"), "A\u{1F3F4}x") // interrupted
        XCTAssertNil(DeviceNaming.clean("\u{E0020}\u{E007F}"))
    }

    func testTruncatesAtZWJSequenceBoundary() {
        // 3 families = 54 bytes; a 4th would pass 63, so it's dropped whole, never cut at a ZWJ.
        let cut = DeviceNaming.clean(String(repeating: family, count: 5))!
        XCTAssertEqual(cut, String(repeating: family, count: 3))
        XCTAssertFalse(cut.unicodeScalars.last == "\u{200D}")
        // Grapheme limit: 39 letters + a family emoji keeps the family; 40 + family drops it whole.
        let a39 = String(repeating: "a", count: 39), a40 = String(repeating: "a", count: 40)
        XCTAssertEqual(DeviceNaming.clean(a39 + "\u{1F44D}")?.count, 40)
        XCTAssertEqual(DeviceNaming.clean(a40 + family), a40)
        // A letter + ZWJ cut at the limit doesn't leave a dangling joiner.
        let joinedAtLimit = DeviceNaming.clean(a40 + "\u{200D}b")!
        XCTAssertEqual(joinedAtLimit, a40)
        XCTAssertEqual(DeviceNaming.clean(joinedAtLimit), joinedAtLimit)
        // A Scotland flag (28 bytes) at the byte limit is kept whole or dropped whole.
        let flagCut = DeviceNaming.clean(String(repeating: "a", count: 36) + scotland)!
        XCTAssertEqual(flagCut, String(repeating: "a", count: 36))
    }

    func testJoinersIdempotentAndLookAlikeUnchanged() {
        for raw in ["\(family) iPhone", "\(scotland)\(scotland)", "\u{0645}\u{06CC}\u{200C}\u{062E}",
                    "\u{200D}a\u{200D}\u{200D}b\u{200D}", String(repeating: "a\u{200D}", count: 50)] {
            let once = DeviceNaming.clean(raw)
            XCTAssertEqual(once.flatMap(DeviceNaming.clean), once, raw)
            assertClean(once)
        }
        // Look-alike detection still ignores the joiners.
        XCTAssertEqual(DeviceNaming.lookAlikeKey("Ga\u{200C}ge"), DeviceNaming.lookAlikeKey("Gage"))
        // In a row label the name is still isolated; the joiners stay inside the isolate.
        let row = NearbyList.build([c("\(family) iPhone", id(7))], paired: [:]).rows[0]
        XCTAssertEqual(row.name, "\(family) iPhone")
        XCTAssertTrue(row.label.hasPrefix(iso("\(family) iPhone")))
    }

    // MARK: - R8-1: rename preview

    func testRenamePreviewRemovedCharacters() {
        let p = DeviceNaming.renamePreview("Gage · Phone", current: "iPhone")
        XCTAssertEqual(p.outcome, .changed)
        XCTAssertEqual(p.name, "Gage Phone")
        XCTAssertTrue(p.removedCharacters)
        XCTAssertFalse(p.shortened)
        XCTAssertEqual(p.notes, ["Some characters aren't allowed and were removed."])
        XCTAssertTrue(DeviceNaming.renamePreview("Gage\u{202E}", current: "x").removedCharacters)
    }

    func testRenamePreviewShortened() {
        let p = DeviceNaming.renamePreview(String(repeating: "b", count: 50), current: "iPhone")
        XCTAssertEqual(p.outcome, .changed)
        XCTAssertEqual(p.name?.count, 40)
        XCTAssertTrue(p.shortened)
        XCTAssertFalse(p.removedCharacters)
        XCTAssertEqual(p.notes, ["Shortened to 40 characters."])
    }

    func testRenamePreviewPlainAndSpacingOnly() {
        // Tidying spaces or keeping real joiners isn't "removed".
        for typed in ["  Gage's   iPhone ", "\(family) phone", "\u{0645}\u{06CC}\u{200C}\u{062E}"] {
            let p = DeviceNaming.renamePreview(typed, current: "iPhone")
            XCTAssertEqual(p.outcome, .changed, typed)
            XCTAssertTrue(p.notes.isEmpty, typed)
        }
        // A stray joiner is removed and reported.
        XCTAssertTrue(DeviceNaming.renamePreview("Gage\u{200D}", current: "x").removedCharacters)
    }

    func testRenameThatCleansToEmptyIsInvalid() {
        for typed in ["", "   ", "\u{200B}", "\u{202E}\u{2066}", "\u{00B7}", "\u{200D}", "\u{E0041}"] {
            let p = DeviceNaming.renamePreview(typed, current: "Gage's iPhone")
            XCTAssertEqual(p.outcome, .invalid, typed.debugDescription)
            XCTAssertNil(p.name)
        }
        XCTAssertTrue(DeviceNaming.renamePreview("   ", current: "x").isBlank)
        XCTAssertFalse(DeviceNaming.renamePreview("\u{200B}", current: "x").isBlank)
    }

    func testRenamePreviewUnchanged() {
        XCTAssertEqual(DeviceNaming.renamePreview("Gage's iPhone ", current: "Gage's iPhone").outcome, .unchanged)
        XCTAssertEqual(DeviceNaming.renamePreview("Gage's\u{202E} iPhone", current: "Gage's iPhone").outcome, .unchanged)
    }
}
