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
                icon(window.appID, size: height - 8)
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

    @ViewBuilder
    private func icon(_ appID: String, size: CGFloat) -> some View {
        if let image = model.appIcons[appID] {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            Image(systemName: "macwindow")
                .font(.system(size: size * 0.55))
                .frame(width: size, height: size)
                .foregroundStyle(.secondary)
        }
    }
}
