import Foundation

/// Which nearby devices a list shows, and how each row is labelled, so fake Bonjour adverts can't
/// bury the real ones (or the rest of the menu) or pass for them. Anyone on the network can
/// advertise any name, so the list is built defensively:
/// - an advert whose `id` isn't a valid ID (`PairingCrypto.isValidID`) is dropped;
/// - rows are keyed by device ID only (`key(advertisedID:name:)`). A display name is only a
///   label: two adverts with the same name are two rows, never one;
/// - one row per device ID; a paired ID keeps the row with the saved name, otherwise the earliest;
/// - paired devices come first, always shown, labelled with the saved name and marked paired;
/// - pinned keys (the device being connected to or paired with) are always shown next;
/// - then at most `limit` others, most recently seen first; the rest are only counted;
/// - every unpaired row with an ID shows a short ID suffix, long enough that no two visible rows
///   share it, so a look-alike name can't make two rows look the same.
public enum NearbyList {
    public struct Candidate: Equatable, Sendable {
        /// The Bonjour service name (a label only).
        public var name: String
        /// The `id` from the TXT record exactly as advertised; nil when there's no `id` key
        /// (protocol 3 and older).
        public var advertisedID: String?
        /// When this candidate's key (`NearbyList.key`) first showed up in the browse results.
        public var firstSeen: Date

        public init(name: String, advertisedID: String?, firstSeen: Date) {
            self.name = name
            self.advertisedID = advertisedID
            self.firstSeen = firstSeen
        }

        public var key: String { NearbyList.key(advertisedID: advertisedID, name: name) }
    }

    public struct Row: Equatable, Sendable {
        /// Index into the candidates.
        public var index: Int
        /// The row's stable identity (`NearbyList.key`).
        public var key: String
        /// The saved name for a paired device, otherwise the advertised name, always through
        /// `DeviceNaming.clean` (so no controls, bidi, line breaks or `·`). Not isolated: put it in
        /// its own `Text`, or use `label` inside other text.
        public var name: String
        public var isPaired: Bool
        /// The start of the device ID, shown after the name (e.g. "3fa2"); nil when not needed.
        public var idSuffix: String?

        /// "⁨Gage's iPhone⁩ · 3fa2" (the name isolated, so it can't reorder the suffix), or just
        /// the isolated name. For visible text only; VoiceOver uses `accessibilityName` and
        /// `accessibilityValue`, which keep the name and the state apart.
        public var label: String {
            let name = DeviceNaming.isolated(name)
            return idSuffix.map { "\(name) \(DeviceNaming.separator) \($0)" } ?? name
        }

        /// VoiceOver label: the name alone.
        public var accessibilityName: String { DeviceNaming.isolated(name) }

        /// VoiceOver value, separate from the name: "paired", "not paired, ID 3 f a 2", or
        /// "paired, ID 3 f a 2". A name containing "Paired" or "· aaaa" is still only the label.
        public var accessibilityValue: String {
            let state = isPaired ? "paired" : "not paired"
            return idSuffix.map { "\(state), ID \(DeviceNaming.spoken($0))" } ?? state
        }
    }

    public struct Listing: Equatable, Sendable {
        /// The rows shown, in display order.
        public var rows: [Row]
        /// How many valid, distinct devices aren't shown.
        public var hiddenCount: Int
        /// Indexes into the candidates, in display order.
        public var visible: [Int] { rows.map(\.index) }
    }

    public static let defaultLimit = 5
    /// Shortest ID suffix shown.
    public static let minimumSuffixLength = 4
    /// Shown for a phone whose name is empty once cleaned.
    public static let unnamed = "Unnamed phone"

    /// A row's identity: the advertised device ID, or (for an advert-less, protocol ≤ 3 row that
    /// can't be paired or connected to anyway) its name. Valid IDs are 32 hex digits, so the two
    /// kinds never collide.
    public static func key(advertisedID: String?, name: String) -> String {
        advertisedID ?? "name:" + name
    }

    /// The valid candidates, one per key (a paired ID keeps the one with its saved name, else the
    /// earliest seen), in candidate order.
    /// - Parameter paired: saved name for each paired device ID.
    public static func unique(_ candidates: [Candidate], paired: [String: String]) -> [Int] {
        var byKey: [String: Int] = [:]
        for (i, c) in candidates.enumerated() {
            if let id = c.advertisedID, !PairingCrypto.isValidID(id) { continue }
            let key = c.key
            if let j = byKey[key],
               !isPreferred(c, over: candidates[j], savedName: c.advertisedID.flatMap { paired[$0] }) { continue }
            byKey[key] = i
        }
        return byKey.values.sorted()
    }

    /// The candidate an automatic reconnect goes to: the one row for `phoneID`, and only if that
    /// ID is paired. Never looked up by name, so a same-name fake is never the target.
    public static func reconnectTarget(_ candidates: [Candidate], phoneID: String, paired: [String: String]) -> Int? {
        guard paired[phoneID] != nil else { return nil }
        return unique(candidates, paired: paired).first { candidates[$0].advertisedID == phoneID }
    }

    /// - Parameters:
    ///   - paired: saved name for each paired device ID.
    ///   - pinned: keys to keep visible whatever the cap (e.g. the one being connected to).
    public static func build(_ candidates: [Candidate], paired: [String: String], pinned: Set<String> = [],
                             limit: Int = defaultLimit) -> Listing {
        let all = unique(candidates, paired: paired)

        func savedName(_ i: Int) -> String? { candidates[i].advertisedID.flatMap { paired[$0] } }
        // Every name shown goes through the one sanitizer (adverts are attacker-controlled; saved
        // names may predate it).
        func displayName(_ i: Int) -> String { DeviceNaming.clean(savedName(i) ?? candidates[i].name) ?? unnamed }
        let byNameOrder: (Int, Int) -> Bool = { a, b in
            (displayName(a), candidates[a].key) < (displayName(b), candidates[b].key)
        }
        let newestFirst: (Int, Int) -> Bool = { a, b in
            let ca = candidates[a], cb = candidates[b]
            if ca.firstSeen != cb.firstSeen { return ca.firstSeen > cb.firstSeen }
            return byNameOrder(a, b)
        }

        let pairedRows = all.filter { savedName($0) != nil }.sorted(by: byNameOrder)
        let others = all.filter { savedName($0) == nil }
        let pinnedRows = others.filter { pinned.contains(candidates[$0].key) }.sorted(by: byNameOrder)
        let rest = others.filter { !pinned.contains(candidates[$0].key) }.sorted(by: newestFirst)
        let shown = Array(rest.prefix(max(0, limit)))
        let visible = pairedRows + pinnedRows + shown

        // A paired row needs a suffix only if another paired row's name looks the same, or its name
        // could pass for the badge ("… Paired"); every other row with an ID always gets one (it has
        // no badge, and its name may be a look-alike).
        var pairedNameCount: [String: Int] = [:]
        for i in pairedRows { pairedNameCount[DeviceNaming.lookAlikeKey(displayName(i)), default: 0] += 1 }
        let suffixed = visible.filter { i in
            guard candidates[i].advertisedID != nil else { return false }
            guard savedName(i) != nil else { return true }
            return pairedNameCount[DeviceNaming.lookAlikeKey(displayName(i)), default: 0] > 1
                || DeviceNaming.imitatesBadge(displayName(i))
        }
        let length = DeviceNaming.distinctPrefixLength(suffixed.compactMap { candidates[$0].advertisedID },
                                                       minimum: minimumSuffixLength)
        let suffixedSet = Set(suffixed)
        let rows = visible.map { i -> Row in
            let c = candidates[i]
            return Row(index: i, key: c.key, name: displayName(i), isPaired: savedName(i) != nil,
                       idSuffix: suffixedSet.contains(i) ? c.advertisedID.map { String($0.prefix(length)) } : nil)
        }
        return Listing(rows: rows, hiddenCount: rest.count - shown.count)
    }

    /// Whether `a` should replace `b` as the one row for an ID.
    private static func isPreferred(_ a: Candidate, over b: Candidate, savedName: String?) -> Bool {
        if let savedName, (a.name == savedName) != (b.name == savedName) { return a.name == savedName }
        if a.firstSeen != b.firstSeen { return a.firstSeen < b.firstSeen }
        return a.name < b.name
    }
}
