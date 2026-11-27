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
}
