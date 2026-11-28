import ScreenshareKit
import SwiftUI
import UIKit

/// The row of Mac windows between the window and a keyboard (Laptop's own, or the system keyboard
/// while typing). Tapping one shows it above and brings it to the front on the Mac, so typing goes
/// to it. The row fills whatever height it's given: short, it's a strip of pills; taller, the
/// buttons grow into tiles with the window's title under the app's name.
struct AppSwitcherBar: View {
    @EnvironmentObject private var model: ReceiverModel
    /// The pane the chosen window goes on.
    let paneID: Int
    /// Opens the list of apps to launch (the + button at the end of the row).
    var onOpenApp: (() -> Void)?
    /// Shown at the right end, outside the scrolling row (the ••• menu while typing).
    var menu: AnyView?

    private let haptics = UISelectionFeedbackGenerator()

    var body: some View {
        GeometryReader { geo in
            let height = min(max(28, geo.size.height - 14), 64)
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if model.windowList.isEmpty {
                                Text(model.isConnected ? "Windows open on your Mac show up here" : "Not connected to your Mac")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                            }
                            ForEach(model.windowList, id: \.id) { window in
                                button(window, height: height)
                                    .id(window.id)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: geo.size.height)
                    }
                    .onChange(of: shownID) { _, id in
                        guard let id else { return }
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                // Pinned at the right end, outside the scrolling row, so they're always in reach.
                if model.isConnected, let onOpenApp {
                    openButton(height: min(height, 44), action: onOpenApp)
                        .padding(.leading, 6)
                        .padding(.trailing, menu == nil ? 10 : 0)
                }
                if let menu {
                    menu.frame(maxHeight: .infinity)
                }
            }
        }
        .background(Color(white: 0.06))
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
        .onAppear {
            haptics.prepare()
            model.requestWindowList()
        }
        .onChange(of: model.isConnected) { _, connected in
            if connected { model.requestWindowList() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mac windows")
    }

    /// The window on this pane right now.
    private var shownID: UInt32? { model.windowList.first { $0.pane == paneID }?.id }

    /// Tall enough for the window's title under the app's name.
    private static func isTile(_ height: CGFloat) -> Bool { height >= 44 }

    private func button(_ window: SharedWindow, height: CGFloat) -> some View {
        let label = WindowSwitcher.label(for: window, in: model.windowList)
        let selected = window.pane == paneID
        let tile = Self.isTile(height)
        // Tiles show the title for every window (like "Finder · Downloads"); pills only when an app has several.
        let subtitle = tile ? (window.title.isEmpty || window.title == window.app ? nil : window.title) : label.title
        let shape = RoundedRectangle(cornerRadius: tile ? 14 : height / 2, style: .continuous)
        return Button {
            guard !selected else { return }
            haptics.selectionChanged()
            model.showWindow(window.id, on: paneID)
        } label: {
            HStack(spacing: tile ? 10 : 6) {
                AppIcon(appID: window.appID, size: tile ? min(40, height - 16) : height - 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label.app)
                        .font(.system(size: tile ? 16 : 13, weight: selected ? .semibold : .medium))
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: tile ? 12 : 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: tile ? 170 : 150, alignment: .leading)
            }
            .padding(.leading, tile ? 10 : 4)
            .padding(.trailing, tile ? 14 : 10)
            .frame(height: height)
            .background(selected ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.08), in: shape)
            .overlay(shape.stroke(selected ? Color.accentColor : Color.clear, lineWidth: 1.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        // Long-press: close this window or quit its app on the Mac.
        .contextMenu {
            Button(role: .destructive) {
                model.closeWindow(window.id)
            } label: {
                Label("Close Window", systemImage: "xmark.square")
            }
            Button(role: .destructive) {
                model.quitApp(window.appID)
            } label: {
                Label("Quit \(label.app)", systemImage: "power")
            }
        }
        .accessibilityLabel(subtitle.map { "\(label.app), \($0)" } ?? label.app)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "" : "Shows this window and brings it to the front on your Mac.")
    }

    private func openButton(height: CGFloat, action: @escaping () -> Void) -> some View {
        let shape = Circle()
        return Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: height, height: height)
            .foregroundStyle(.secondary)
            .overlay(shape.strokeBorder(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open an app on your Mac")
    }
}

/// An app's icon from the Mac, or a plain window symbol until it arrives.
struct AppIcon: View {
    @EnvironmentObject private var model: ReceiverModel
    let appID: String
    let size: CGFloat

    var body: some View {
        if let image = model.appIcons[appID] {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: size * 0.6))
                .frame(width: size, height: size)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}

/// Shown on a pane with no window yet: the Mac's windows to tap, so everything is chosen from the phone.
struct WindowPicker: View {
    @EnvironmentObject private var model: ReceiverModel
    let paneID: Int
    var onOpenApp: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            if model.windowList.isEmpty {
                ProgressView()
                Text("Looking for windows on your Mac…").font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 8)], spacing: 8) {
                        ForEach(model.windowList, id: \.id) { window in
                            tile(window)
                        }
                        if let onOpenApp {
                            Button(action: onOpenApp) {
                                Label("Open app", systemImage: "plus")
                                    .font(.callout.weight(.medium))
                                    .frame(maxWidth: .infinity, minHeight: 34)
                                    .padding(10)
                                    .foregroundStyle(.secondary)
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { model.requestWindowList() }
    }

    private func tile(_ window: SharedWindow) -> some View {
        let label = WindowSwitcher.label(for: window, in: model.windowList)
        let elsewhere = window.pane != nil && window.pane != paneID
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            model.showWindow(window.id, on: paneID)
        } label: {
            HStack(spacing: 10) {
                AppIcon(appID: window.appID, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label.app).font(.callout.weight(.medium))
                    Text(window.title.isEmpty ? (elsewhere ? "On the other side" : " ") : window.title)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(window.title.isEmpty ? label.app : "\(label.app), \(window.title)")
    }
}

/// The Mac's installed apps, searchable. Tapping one opens it on the Mac and shows its window here.
struct OpenAppSheet: View {
    @EnvironmentObject private var model: ReceiverModel
    @Environment(\.dismiss) private var dismiss
    let paneID: Int
    @State private var query = ""

    private var results: [LaunchableApp] { WindowSwitcher.search(model.apps, query: query) }

    var body: some View {
        NavigationStack {
            Group {
                if model.apps.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(model.isConnected ? "Getting the apps on your Mac…" : "Not connected to your Mac")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 92, maximum: 120), spacing: 12)], spacing: 16) {
                            ForEach(results, id: \.appID) { app in
                                Button {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    model.launchApp(app.appID, on: paneID)
                                    dismiss()
                                } label: {
                                    VStack(spacing: 6) {
                                        AppIcon(appID: app.appID, size: 52)
                                        Text(app.name)
                                            .font(.caption)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.center)
                                            .frame(height: 30, alignment: .top)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Open \(app.name)")
                            }
                        }
                        .padding()
                    }
                }
            }
            .navigationTitle("Open an app")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search apps on your Mac")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .onAppear { model.requestApps() }
        .preferredColorScheme(.dark)
    }
}
