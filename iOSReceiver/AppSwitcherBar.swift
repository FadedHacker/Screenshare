import ScreenshareKit
import SwiftUI
import UIKit

/// Laptop posture: the strip between the window and the keyboard, with a button for each Mac
/// window. Tapping one shows it above and brings it to the front on the Mac, so typing goes to it.
struct AppSwitcherBar: View {
    @EnvironmentObject private var model: ReceiverModel
    /// The pane the chosen window goes on (the laptop's one window).
    let paneID: Int

    private let haptics = UISelectionFeedbackGenerator()

    var body: some View {
        GeometryReader { geo in
            let buttonHeight = max(28, geo.size.height - 10)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if model.windowList.isEmpty {
                            Text(model.isConnected ? "Windows open on your Mac show up here" : "Not connected to your Mac")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                        }
                        ForEach(model.windowList, id: \.id) { window in
                            button(window, height: buttonHeight)
                                .id(window.id)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .leading)
                }
                .onChange(of: shownID) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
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

    private func button(_ window: SharedWindow, height: CGFloat) -> some View {
        let label = WindowSwitcher.label(for: window, in: model.windowList)
        let selected = window.pane == paneID
        return Button {
            guard !selected else { return }
            haptics.selectionChanged()
            model.showWindow(window.id, on: paneID)
        } label: {
            HStack(spacing: 6) {
                AppIcon(appID: window.appID, size: height - 8)
                VStack(alignment: .leading, spacing: 0) {
                    Text(label.app)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    if let title = label.title {
                        Text(title)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: 150, alignment: .leading)
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .frame(height: height)
            .background(selected ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.08), in: Capsule())
            .overlay(Capsule().stroke(selected ? Color.accentColor : Color.clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label.title.map { "\(label.app), \($0)" } ?? label.app)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "" : "Shows this window and brings it to the front on your Mac.")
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
            Image(systemName: "macwindow")
                .font(.system(size: size * 0.55))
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

    var body: some View {
        VStack(spacing: 10) {
            Text("Choose a window").font(.headline)
            if model.windowList.isEmpty {
                ProgressView()
                Text("Looking for windows on your Mac…").font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 8)], spacing: 8) {
                        ForEach(model.windowList, id: \.id) { window in
                            tile(window)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(.top, 16)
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
