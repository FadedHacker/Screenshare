import Foundation

/// Which Mac window (by window ID) is shown on which pane.
public enum Assignments {
    /// Carries assignments over to a new set of panes (fold, unfold, rotate, or a reconnect).
    /// Panes that still exist keep their window. Folding from two panes to one keeps the first
    /// pane's window. Windows missing from `existing` (closed since) are dropped.
    public static func carry(_ old: [Int: UInt32], to paneIDs: [Int], existing: Set<UInt32>? = nil) -> [Int: UInt32] {
        let live = old.filter { existing?.contains($0.value) ?? true }
        let ids = Set(paneIDs)
        var kept = live.filter { ids.contains($0.key) }
        if kept.isEmpty, let first = live.min(by: { $0.key < $1.key }), let pane = paneIDs.min() {
            kept[pane] = first.value
        }
        return kept
    }
}
