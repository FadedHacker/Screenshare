import Foundation

/// The phone's row of Mac windows to switch between (laptop posture): what's accepted from the
/// sender, and how each window is labelled.
public enum WindowSwitcher {
    /// At most this many windows are listed; the rest are dropped.
    public static let maxWindows = 64
    /// Icons are rendered this many pixels square.
    public static let iconPixels = 96
    /// A larger icon is ignored.
    public static let maxIconBytes = 64 << 10
    /// At most this many app icons are kept per connection (open windows' apps and the app catalog).
    public static let maxIcons = 512
    /// At most this many apps are listed to open.
    public static let maxApps = 400

    /// The app catalog as the phone keeps it: names cleaned, no repeated IDs, at most `maxApps`.
    public static func sanitize(_ apps: [LaunchableApp]) -> [LaunchableApp] {
        var seen = Set<String>()
        var out: [LaunchableApp] = []
        for app in apps where out.count < maxApps && !app.appID.isEmpty && app.appID.utf8.count <= 255 && !seen.contains(app.appID) {
            guard let name = DeviceNaming.clean(app.name) else { continue }
            seen.insert(app.appID)
            out.append(LaunchableApp(appID: app.appID, name: name))
        }
        return out
    }

    /// Apps whose name contains every word of `query` (case and accents ignored), best matches first:
    /// names that start with the query, then the rest, each in catalog order.
    public static func search(_ apps: [LaunchableApp], query: String) -> [LaunchableApp] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return apps }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let matches = apps.filter { app in words.allSatisfy { app.name.range(of: $0, options: options) != nil } }
        let starts = matches.filter { $0.name.range(of: query.trimmingCharacters(in: .whitespaces), options: options.union(.anchored)) != nil }
        return starts + matches.filter { !starts.contains($0) }
    }

    /// The list as the phone keeps it: names and titles cleaned (`DeviceNaming.clean`: no
    /// controls, bidi or line breaks, short), no repeated IDs, unknown panes dropped, at most
    /// `maxWindows`. A window whose app name cleans to nothing is called "Window".
    public static func sanitize(_ windows: [SharedWindow]) -> [SharedWindow] {
        var seen = Set<UInt32>()
        var out: [SharedWindow] = []
        for w in windows where out.count < maxWindows && !seen.contains(w.id) {
            seen.insert(w.id)
            out.append(SharedWindow(id: w.id,
                                    app: DeviceNaming.clean(w.app) ?? "Window",
                                    appID: String(w.appID.prefix(255)),
                                    title: DeviceNaming.clean(w.title) ?? "",
                                    pane: w.pane.flatMap { InputSanitizer.paneIDs.contains($0) ? $0 : nil }))
        }
        return out
    }

    /// What a window's button says: the app's name, plus the title when the app has more than one
    /// window in the list (or nothing but the app name when the title is empty or just repeats it).
    public static func label(for window: SharedWindow, in windows: [SharedWindow]) -> (app: String, title: String?) {
        let several = windows.lazy.filter { $0.appID == window.appID }.prefix(2).count > 1
        guard several, !window.title.isEmpty, window.title != window.app else { return (window.app, nil) }
        return (window.app, window.title)
    }

    /// The list after the phone asked for `windowID` on `paneID`, before the sender confirms: so the
    /// button lights up at once.
    public static func showing(_ windowID: UInt32, on paneID: Int, in windows: [SharedWindow]) -> [SharedWindow] {
        windows.map { w in
            var w = w
            if w.id == windowID { w.pane = paneID } else if w.pane == paneID { w.pane = nil }
            return w
        }
    }
}
