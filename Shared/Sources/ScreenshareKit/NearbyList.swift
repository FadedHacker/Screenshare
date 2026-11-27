import Foundation

/// Which nearby devices a list shows, so fake Bonjour adverts can't bury the real ones (or the
/// rest of the menu). Anyone on the network can advertise, so the list is built defensively:
/// - an advert whose `id` isn't a valid ID (`PairingCrypto.isValidID`) is dropped;
/// - one row per device ID (and per name); a paired ID keeps the row with the saved name;
/// - paired devices come first and are always shown;
/// - pinned names (the device being connected to or paired with) are always shown next;
/// - then at most `limit` others, most recently seen first; the rest are only counted.
public enum NearbyList {
    public struct Candidate: Equatable, Sendable {
        /// The Bonjour service name.
        public var name: String
        /// The `id` from the TXT record exactly as advertised; nil when there's no `id` key
        /// (protocol 3 and older).
        public var advertisedID: String?
        /// When this name first showed up in the browse results.
        public var firstSeen: Date

        public init(name: String, advertisedID: String?, firstSeen: Date) {
            self.name = name
            self.advertisedID = advertisedID
            self.firstSeen = firstSeen
        }
    }

    public struct Listing: Equatable, Sendable {
        /// Indexes into the candidates, in display order.
        public var visible: [Int]
        /// How many valid, distinct devices aren't shown.
        public var hiddenCount: Int
    }

    public static let defaultLimit = 5

    /// - Parameters:
    ///   - paired: saved name for each paired device ID.
    ///   - pinned: names to keep visible whatever the cap (e.g. the one being connected to).
    public static func build(_ candidates: [Candidate], paired: [String: String], pinned: Set<String> = [],
                             limit: Int = defaultLimit) -> Listing {
        // Valid adverts only, one per name (the earliest seen).
        var byName: [String: Int] = [:]
        for (i, c) in candidates.enumerated() {
            if let id = c.advertisedID, !PairingCrypto.isValidID(id) { continue }
            if let j = byName[c.name], !isPreferred(c, over: candidates[j], savedName: nil) { continue }
            byName[c.name] = i
        }
        // One per device ID: a paired ID keeps the row with its saved name, otherwise the earliest seen.
        var byID: [String: Int] = [:]
        var noID: [Int] = []
        for i in byName.values {
            let c = candidates[i]
            guard let id = c.advertisedID else { noID.append(i); continue }
            if let j = byID[id], !isPreferred(c, over: candidates[j], savedName: paired[id]) { continue }
            byID[id] = i
        }
        let all = Array(byID.values) + noID

        func isPaired(_ i: Int) -> Bool { candidates[i].advertisedID.map { paired[$0] != nil } ?? false }
        let byNameOrder: (Int, Int) -> Bool = { a, b in
            (candidates[a].name, a) < (candidates[b].name, b)
        }
        let newestFirst: (Int, Int) -> Bool = { a, b in
            let ca = candidates[a], cb = candidates[b]
            if ca.firstSeen != cb.firstSeen { return ca.firstSeen > cb.firstSeen }
            return byNameOrder(a, b)
        }

        let pairedRows = all.filter(isPaired).sorted(by: byNameOrder)
        let others = all.filter { !isPaired($0) }
        let pinnedRows = others.filter { pinned.contains(candidates[$0].name) }.sorted(by: byNameOrder)
        let rest = others.filter { !pinned.contains(candidates[$0].name) }.sorted(by: newestFirst)
        let shown = Array(rest.prefix(max(0, limit)))
        return Listing(visible: pairedRows + pinnedRows + shown, hiddenCount: rest.count - shown.count)
    }

    /// Whether `a` should replace `b` as the one row for a name or ID.
    private static func isPreferred(_ a: Candidate, over b: Candidate, savedName: String?) -> Bool {
        if let savedName, (a.name == savedName) != (b.name == savedName) { return a.name == savedName }
        if a.firstSeen != b.firstSeen { return a.firstSeen < b.firstSeen }
        return a.name < b.name
    }
}
