import Foundation

/// The name a phone advertises over Bonjour and shows on the Mac.
public enum DeviceNaming {
    /// Bonjour service names are at most 63 bytes of UTF-8.
    public static let maxBytes = 63

    /// Since iOS 16, the system name is just the model ("iPhone") unless the app has a special
    /// entitlement, so two phones would collide. In that case add a short, stable suffix.
    public static func defaultName(systemName: String, model: String, suffix: String) -> String {
        let system = clean(systemName)
        if let system, system != model { return system }
        return clean("\(model) \(suffix)") ?? model
    }

    /// Longest name shown, in user-perceived characters (grapheme clusters).
    public static let maxGraphemes = 40

    /// The separator between a name and its ID suffix ("Name · 3fa2"). Names never contain it
    /// (or a look-alike), so only the real suffix ever follows one.
    public static let separator: Character = "·"
    /// The separator and characters that look like it: middle dots, bullets, katakana dots.
    static let separatorLookAlikes: Set<Unicode.Scalar> = [
        "\u{00B7}", "\u{0387}", "\u{2022}", "\u{2027}", "\u{2219}", "\u{22C5}", "\u{30FB}", "\u{FF65}",
        "\u{2024}", "\u{2981}", "\u{1427}", "\u{18FB}", "\u{0E4F}", "\u{2E31}", "\u{2E33}", "\u{A78F}",
    ]

    /// **The one sanitizer** for every device name that came from outside this app's own UI
    /// (Bonjour advert names, hello/pairing names, Keychain-saved names) and for names the user
    /// types. Everything shown goes through this, then `isolated` when it's put into other text.
    /// - removes every control (Cc) and format (Cf) character: C0/C1 controls (BEL, tab, …), bidi
    ///   embeddings/overrides/isolates/marks (U+202A–E, U+2066–9, U+200E/F, U+061C), zero-width
    ///   characters (U+200B, U+2060, U+FEFF), soft hyphen, tags, with two exceptions that real names
    ///   need (R8-2):
    ///   - ZWNJ/ZWJ (U+200C/D) are kept when both neighbours are visible characters (so family
    ///     emoji and Persian/Indic names survive); at the start or end, doubled, or next to a space,
    ///     a removed character or a `·` they're still removed;
    ///   - tag characters (U+E0020–E007F) are kept only in a whole emoji tag sequence: U+1F3F4, one
    ///     or more of U+E0020–E007E, then U+E007F (e.g. the Scotland flag). Lone tags are removed.
    /// - removes line and paragraph separators (Zl/Zp: U+2028, U+2029) and other newlines anywhere
    ///   in the name, not just at the ends;
    /// - replaces the suffix separator `·` and its look-alikes with a space;
    /// - collapses every run of whitespace to one space and trims the ends;
    /// - NFC-normalizes, then keeps at most `maxGraphemes` whole characters and `maxBytes` UTF-8
    ///   bytes (the Bonjour limit), never cutting a character (grapheme cluster, so an emoji ZWJ or
    ///   tag sequence) in half.
    /// Nil if nothing is left. Idempotent: `clean(clean(x)!) == clean(x)`.
    public static func clean(_ name: String) -> String? {
        let full = filtered(name)
        var result = ""
        for character in full {
            guard result.count < maxGraphemes,
                  result.utf8.count + String(character).utf8.count <= maxBytes else { break }
            result.append(character)
        }
        // A cut can end on a letter + ZWJ/ZWNJ cluster; filtering again drops the dangling joiner.
        result = filtered(result)
        return result.isEmpty ? nil : result
    }

    /// `clean` without the length limits: filtered, whitespace-collapsed, trimmed and NFC.
    static func filtered(_ name: String) -> String {
        let scalars = Array(name.unicodeScalars)
        let keptTags = tagSequenceIndices(scalars)
        func isVisible(_ i: Int) -> Bool {
            guard scalars.indices.contains(i) else { return false }
            let s = scalars[i]
            return !isRemoved(s) && !isSpaceLike(s)
        }
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for (i, s) in scalars.enumerated() {
            if isJoiner(s) {
                // Kept only between two visible characters (raw neighbours, so doubled ones go).
                guard isVisible(i - 1), isVisible(i + 1) else { continue }
            } else if isTag(s) {
                guard keptTags.contains(i) else { continue }
            } else if isRemoved(s) {
                continue
            } else if isSpaceLike(s) {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace { out.append(" "); pendingSpace = false }
            out.append(s)
        }
        return String(out).precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
    }

    private static func isJoiner(_ s: Unicode.Scalar) -> Bool { s.value == 0x200C || s.value == 0x200D }
    private static func isTag(_ s: Unicode.Scalar) -> Bool { (0xE0020...0xE007F).contains(s.value) }

    /// Indices of tag characters that are part of a valid emoji tag sequence
    /// (U+1F3F4, U+E0020–E007E ×1+, U+E007F).
    private static func tagSequenceIndices(_ scalars: [Unicode.Scalar]) -> Set<Int> {
        var kept = Set<Int>()
        var i = 0
        while i < scalars.count {
            guard scalars[i].value == 0x1F3F4 else { i += 1; continue }
            var j = i + 1
            while j < scalars.count, (0xE0020...0xE007E).contains(scalars[j].value) { j += 1 }
            if j > i + 1, j < scalars.count, scalars[j].value == 0xE007F {
                kept.formUnion((i + 1)...j)
                i = j + 1
            } else {
                i = max(j, i + 1)
            }
        }
        return kept
    }

    // MARK: - Renaming (R8-1)

    /// What saving a typed name would do, so the rename UI can show it before saving.
    public struct RenamePreview: Equatable {
        public enum Outcome: Equatable {
            /// Nothing that can be shown is left; the phone keeps its current name.
            case invalid
            /// Cleans to the current name.
            case unchanged
            /// Saves as `name`.
            case changed
        }
        public let outcome: Outcome
        /// The name that would be used (`clean(typed)`), nil when invalid.
        public let name: String?
        /// Characters that aren't allowed (controls, invisible characters, `·` look-alikes) were removed.
        public let removedCharacters: Bool
        /// The name was cut to `maxGraphemes` characters / `maxBytes` bytes.
        public let shortened: Bool
        /// The typed text was empty or only spaces (as opposed to only disallowed characters).
        public let isBlank: Bool

        /// Short notes for the user, in order, also announced to VoiceOver.
        public var notes: [String] {
            var notes: [String] = []
            if removedCharacters { notes.append("Some characters aren't allowed and were removed.") }
            if shortened, let name { notes.append("Shortened to \(name.count) characters.") }
            return notes
        }
    }

    /// The preview for renaming to `typed` when the current name is `current`.
    public static func renamePreview(_ typed: String, current: String) -> RenamePreview {
        let full = filtered(typed)
        let cleaned = clean(typed)
        // What's left if only spacing is tidied: anything else that differs was removed.
        let spacingOnly = collapsedWhitespace(typed).precomposedStringWithCanonicalMapping
        let removed = full != spacingOnly
        let shortened = cleaned != nil && cleaned != full
        let outcome: RenamePreview.Outcome
        if cleaned == nil { outcome = .invalid } else if cleaned == clean(current) { outcome = .unchanged } else { outcome = .changed }
        return RenamePreview(outcome: outcome, name: cleaned, removedCharacters: removed, shortened: shortened,
                             isBlank: spacingOnly.isEmpty)
    }

    /// Runs of Unicode white space collapsed to one space, ends trimmed. Nothing removed.
    private static func collapsedWhitespace(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in s.unicodeScalars {
            let category = scalar.properties.generalCategory
            if category == .spaceSeparator || scalar.properties.isWhitespace {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace { out.append(" "); pendingSpace = false }
            out.append(scalar)
        }
        return String(out)
    }

    /// `clean(name)`, or `fallback` if nothing is left, wrapped in `isolated`, ready to put into text.
    public static func display(_ name: String?, fallback: String) -> String {
        isolated(name.flatMap(clean) ?? fallback)
    }

    /// Wraps a name in a Unicode first-strong isolate (FSI … PDI), so even a legitimate
    /// right-to-left name can't reorder the text around it (e.g. the ID suffix after it).
    public static func isolated(_ name: String) -> String {
        "\u{2068}\(name)\u{2069}"
    }

    /// An ID suffix for VoiceOver, one character at a time ("3 f a 2").
    public static func spoken(_ id: some StringProtocol) -> String {
        id.map(String.init).joined(separator: " ")
    }

    /// Whether a name could be read as carrying the "Paired" badge: it is, or ends with,
    /// "Paired" (ignoring case, accents and width).
    public static func imitatesBadge(_ name: String) -> Bool {
        let key = (clean(name) ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                              locale: nil)
        return key.hasSuffix("paired")
    }

    private static func isRemoved(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .control, .format, .surrogate: return !isSpaceLike(s)
        default: return false
        }
    }

    /// Characters that become a (collapsed) space: whitespace, tab, newlines, U+2028/2029 and the
    /// separator look-alikes.
    private static func isSpaceLike(_ s: Unicode.Scalar) -> Bool {
        if separatorLookAlikes.contains(s) { return true }
        switch s.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator: return true
        // Unicode White_Space only (tab, LF, VT, FF, CR, NEL, …): Foundation's set also has
        // zero-width characters, which are removed instead.
        default: return s.properties.isWhitespace
        }
    }

    /// A random 4-character suffix like "7KQ2" (no 0/O or 1/I, so it's easy to read).
    public static func randomSuffix() -> String {
        let chars = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        return String((0..<4).map { _ in chars.randomElement()! })
    }
    // MARK: - Telling same-name devices apart

    /// What two names are compared by to see if they'd look the same: compatibility-normalized,
    /// without spaces, control or invisible format characters, and case-, accent- and width-folded.
    /// (It can't catch every look-alike, e.g. Cyrillic letters, so lists don't rely on it alone.)
    public static func lookAlikeKey(_ name: String) -> String {
        let normalized = name.precomposedStringWithCompatibilityMapping
        let kept = normalized.unicodeScalars.filter { s in
            !CharacterSet.whitespacesAndNewlines.contains(s) && !CharacterSet.controlCharacters.contains(s)
                && s.properties.generalCategory != .format
        }
        return String(String.UnicodeScalarView(kept))
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// The shortest prefix length (at least `minimum`, at most the longest ID) at which these
    /// distinct IDs all differ.
    public static func distinctPrefixLength(_ ids: [String], minimum: Int = 4) -> Int {
        let sorted = Set(ids).sorted()
        var length = minimum
        for (a, b) in zip(sorted, sorted.dropFirst()) {
            let common = zip(a, b).prefix { $0 == $1 }.count
            length = max(length, common + 1)
        }
        return min(length, max(minimum, sorted.map(\.count).max() ?? minimum))
    }

    /// Labels for a list of devices (e.g. paired Macs): the cleaned name in an isolate (see
    /// `clean`, `isolated`), plus " · " and the start of the ID for every device whose name looks
    /// the same as another one's, or that could pass for the "Paired" badge.
    public static func labels(_ devices: [(id: String, name: String)], minimum: Int = 4,
                              fallback: String = "Unnamed device") -> [String] {
        let names = devices.map { clean($0.name) ?? fallback }
        var count: [String: Int] = [:]
        for name in names { count[lookAlikeKey(name), default: 0] += 1 }
        let needsSuffix = names.map { count[lookAlikeKey($0), default: 0] > 1 || imitatesBadge($0) }
        let length = distinctPrefixLength(zip(devices, needsSuffix).filter(\.1).map(\.0.id), minimum: minimum)
        return zip(devices, zip(names, needsSuffix)).map { d, item in
            item.1 ? "\(isolated(item.0)) \(separator) \(d.id.prefix(length))" : isolated(item.0)
        }
    }

    /// The ID in groups of 4 (e.g. "3fa2 81c0 …"), for showing on the device itself so the user can
    /// match it to the suffix the other device shows.
    public static func groupedID(_ id: String) -> String {
        stride(from: 0, to: id.count, by: 4).map { start -> String in
            let from = id.index(id.startIndex, offsetBy: start)
            let to = id.index(from, offsetBy: 4, limitedBy: id.endIndex) ?? id.endIndex
            return String(id[from..<to])
        }.joined(separator: " ")
    }
}
