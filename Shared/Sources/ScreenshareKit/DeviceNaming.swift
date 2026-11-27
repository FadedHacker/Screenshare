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

    /// Trims a name the user typed and shortens it to fit Bonjour. Nil if nothing is left.
    public static func clean(_ name: String) -> String? {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .controlCharacters).joined()
        while s.utf8.count > maxBytes { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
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

    /// Labels for a list of devices (e.g. paired Macs): the name, plus " · " and the start of the
    /// ID for every device whose name looks the same as another one's.
    public static func labels(_ devices: [(id: String, name: String)], minimum: Int = 4) -> [String] {
        var count: [String: Int] = [:]
        for d in devices { count[lookAlikeKey(d.name), default: 0] += 1 }
        let clashing = devices.filter { count[lookAlikeKey($0.name), default: 0] > 1 }.map(\.id)
        let length = distinctPrefixLength(clashing, minimum: minimum)
        return devices.map { d in
            count[lookAlikeKey(d.name), default: 0] > 1 ? "\(d.name) · \(d.id.prefix(length))" : d.name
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
