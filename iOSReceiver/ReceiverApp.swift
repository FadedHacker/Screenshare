import ScreenshareKit
import SwiftUI

@main
struct ReceiverApp: App {
    @StateObject private var model = ReceiverModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .onAppear { model.start() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: model.start()
            case .background: model.stop()
            default: break
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: ReceiverModel
    @Environment(\.displayScale) private var displayScale
    @AppStorage("layoutPreference") private var preferenceRaw = LayoutPreference.automatic.rawValue
    /// Edge to edge, under the camera cutout and rounded corners, with the menu button faded.
    @AppStorage("fillScreen") private var fillScreen = false
    @State private var keyboardUp = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var forgetting: PairedPeer?

    private var preference: LayoutPreference { LayoutPreference(rawValue: preferenceRaw) ?? .automatic }

    var body: some View {
        GeometryReader { geo in
            let layout = PaneLayout.make(width: geo.size.width, height: geo.size.height, preference: preference)
            ZStack(alignment: .topLeading) {
                ForEach(layout.frames, id: \.id) { frame in
                    pane(frame.id)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.x, y: frame.y)
                }
                if let keyboard = layout.keyboard {
                    LaptopKeyboard { model.send($0, pane: 0) }
                        .frame(width: keyboard.width, height: keyboard.height)
                        .offset(x: keyboard.x, y: keyboard.y)
                }
                KeyCatcher(isActive: $keyboardUp) { model.sendKey($0) }
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
            }
            .onAppear { model.updateLayout(layout, scale: displayScale, fill: fillScreen) }
            .onChange(of: layout) { _, new in model.updateLayout(new, scale: displayScale, fill: fillScreen) }
            .onChange(of: fillScreen) { _, fill in model.updateLayout(layout, scale: displayScale, fill: fill) }
        }
        // The system keyboard floats over the video rather than shrinking it, which would restart the streams.
        .ignoresSafeArea(.keyboard)
        .ignoresSafeArea(.container, edges: fillScreen ? .all : [])
        .background(Color.black.ignoresSafeArea())
        .overlay {
            // While a code is showing: always before the first Mac pairs, or when asked for.
            if model.pairRequested || (!model.isConnected && model.pairing.state != .closed) {
                PairingCard()
            }
        }
        .overlay(alignment: preference == .laptop ? .topTrailing : .bottomTrailing) { controls }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .alert("Rename this phone", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { model.rename(newName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This is the name your Mac shows in its list of phones.")
        }
        .alert("Forget \(forgetting?.name ?? "this Mac")?", isPresented: Binding(get: { forgetting != nil },
                                                                              set: { if !$0 { forgetting = nil } })) {
            Button("Forget", role: .destructive) {
                if let mac = forgetting { model.forget(mac) }
                forgetting = nil
            }
            Button("Cancel", role: .cancel) { forgetting = nil }
        } message: {
            Text("It won't be able to connect until you pair it again with a new code.")
        }
    }

    @ViewBuilder
    private func pane(_ id: Int) -> some View {
        ZStack(alignment: .top) {
            PaneVideo(renderer: model.renderers[id]) { model.send($0, pane: id) }
            if let title = model.titles[id] {
                TitleChip(title: title)
            } else {
                waiting(id)
            }
        }
        .overlay {
            if model.focusedPane == id && keyboardUp {
                RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor.opacity(0.6), lineWidth: 2).allowsHitTesting(false)
            }
        }
    }

    private func waiting(_ id: Int) -> some View {
        VStack(spacing: 12) {
            Image(systemName: model.isConnected ? "macwindow" : "laptopcomputer.and.iphone")
                .font(.system(size: 44, weight: .light))
            Text(model.isConnected ? "Pick a window for this side" : "Waiting for your Mac")
                .font(.headline)
            Text(model.isConnected
                 ? "Use the Screenshare menu on your Mac's menu bar."
                 : model.pairedMacs.isEmpty
                 ? "Open Screenshare on your Mac and pair with “\(model.deviceName)”."
                 : "Open Screenshare on your Mac and connect to “\(model.deviceName)”.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private var controls: some View {
        Menu {
            Picker("Layout", selection: $preferenceRaw) {
                Label("Automatic", systemImage: "rectangle.split.2x1").tag(LayoutPreference.automatic.rawValue)
                Label("One window", systemImage: "rectangle").tag(LayoutPreference.single.rawValue)
                Label("Two windows", systemImage: "rectangle.split.2x1.fill").tag(LayoutPreference.split.rawValue)
                Label("Span when unfolded", systemImage: "arrow.left.and.right.square").tag(LayoutPreference.span.rawValue)
                Label("Laptop (keyboard below)", systemImage: "laptopcomputer").tag(LayoutPreference.laptop.rawValue)
            }
            Toggle(isOn: $fillScreen) {
                Label("Fill screen", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            if preference != .laptop {
                Button {
                    keyboardUp.toggle()
                } label: {
                    Label(keyboardUp ? "Hide keyboard" : "Keyboard", systemImage: "keyboard")
                }
            }
            Button {
                newName = model.deviceName
                renaming = true
            } label: {
                Label("Rename this phone…", systemImage: "pencil")
            }
            Button {
                model.pairNewMac()
            } label: {
                Label("Pair a new Mac…", systemImage: "plus.rectangle.on.rectangle")
            }
            if !model.pairedMacs.isEmpty {
                Menu {
                    ForEach(model.pairedMacs, id: \.id) { mac in
                        Button(role: .destructive) {
                            forgetting = mac
                        } label: {
                            Label(model.connectedMac?.id == mac.id ? "Forget this Mac (\(mac.name))" : "Forget \(mac.name)",
                                  systemImage: "xmark.circle")
                        }
                    }
                } label: {
                    Label("Paired Macs", systemImage: "laptopcomputer")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
                .opacity(fillScreen ? 0.15 : 0.7)
        }
        .padding(10)
    }
}

/// The pairing code to type on the Mac, or how long until a new one after too many wrong codes.
private struct PairingCard: View {
    @EnvironmentObject private var model: ReceiverModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.laptopcomputer").font(.system(size: 36, weight: .light))
            switch model.pairing.state {
            case .open(let offer):
                Text("Pair with your Mac").font(.headline)
                Text(PairingCode.display(offer.code))
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .accessibilityLabel(offer.code.map(String.init).joined(separator: " "))
                Text("In Screenshare on your Mac, choose “\(model.deviceName)” and type this code.")
                    .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
            case .lockedOut(let until):
                Text("Too many wrong codes").font(.headline)
                Text("A new code appears in \(Text(until, style: .relative)).")
                    .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
            case .closed:
                ProgressView()
            }
            if model.pairRequested {
                Button("Cancel") { model.cancelPairing() }
            }
        }
        .padding(24)
        .frame(maxWidth: 340)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .padding(24)
    }
}

/// Shows the window's name for a moment when a stream starts.
private struct TitleChip: View {
    let title: String
    @State private var visible = true

    var body: some View {
        Text(title)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, 8)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
            .task(id: title) {
                visible = true
                try? await Task.sleep(for: .seconds(2))
                withAnimation(.easeOut(duration: 0.4)) { visible = false }
            }
    }
}
