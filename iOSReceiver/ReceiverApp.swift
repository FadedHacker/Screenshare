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
    /// Where the system keyboard's top edge is, in window coordinates (nil while it's hidden).
    @State private var keyboardTop: CGFloat?
    /// The list of the Mac's apps to open is showing.
    @State private var openingApp = false
    /// The system keyboard was up when the app list opened, so it comes back after.
    @State private var resumeTyping = false
    @State private var renaming = false
    @State private var forgetting: PairedPeer?

    private var preference: LayoutPreference { LayoutPreference(rawValue: preferenceRaw) ?? .automatic }

    /// Typing with the system keyboard: one window on top and the app row down to the keyboard.
    /// The size the panes are laid out in (kept for choices made outside the GeometryReader).
    @State private var screenSize: CGSize = .zero
    /// The window this view is in (not a global lookup: the phone has two screens).
    @State private var windowBox = WindowBox()

    /// The refresh rate of the screen this window is on now.
    private var maxFPS: Int { windowBox.window?.windowScene?.screen.maximumFramesPerSecond ?? 60 }

    /// Laptop is chosen and the screen is big enough for it (not the folded phone's cover screen).
    private var laptopShowing: Bool {
        preference == .laptop && min(screenSize.width, screenSize.height) >= PaneLayout.unfoldedMinShortSide
    }

    /// The typing layout (one window, app row down to the system keyboard) is for the other layouts;
    /// Laptop has its own keyboard, and folded it shows the window full screen instead.
    private var typing: Bool { keyboardUp && preference != .laptop }

    /// Folded in Laptop: the cover screen shows the Mac window edge to edge, as a landscape window.
    private func foldedLaptop(_ size: CGSize) -> Bool {
        preference == .laptop && min(size.width, size.height) < PaneLayout.unfoldedMinShortSide
    }

    /// Folded in Laptop with the phone held upright: the landscape window is drawn turned a quarter
    /// turn (turn the phone so its top points left). Held sideways, the screen is already landscape.
    private func isSideways(_ size: CGSize) -> Bool {
        foldedLaptop(size) && size.height > size.width
    }

    /// Tells the model about a new layout. Folded in Laptop, the window is always streamed at the
    /// cover screen's landscape shape, filled edge to edge, so turning the phone restarts nothing.
    private func relayout(_ layout: PaneLayout, size: CGSize, fill: Bool) {
        if foldedLaptop(size) {
            let landscape = PaneLayout(posture: .single, frames: [PaneFrame(id: 0, x: 0, y: 0,
                                                                            width: max(size.width, size.height),
                                                                            height: min(size.width, size.height))])
            model.updateLayout(landscape, scale: displayScale, fill: true, maxFPS: maxFPS)
        } else {
            model.updateLayout(layout, scale: displayScale, fill: fill, maxFPS: maxFPS)
        }
    }

    /// Which pane a window or app chosen from the row or list goes on.
    private var targetPane: Int { typing || laptopShowing ? 0 : model.focusedPane }

    private func openApp() {
        resumeTyping = keyboardUp
        openingApp = true
    }

    var body: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .global)
            let covered = keyboardTop.map { max(0, frame.maxY - $0) } ?? 0
            let layout = typing
                ? PaneLayout.typing(width: geo.size.width, height: geo.size.height, keyboardHeight: covered)
                : PaneLayout.make(width: geo.size.width, height: geo.size.height, preference: preference)
            ZStack(alignment: .topLeading) {
                let sideways = isSideways(geo.size)
                ForEach(layout.frames, id: \.id) { frame in
                    pane(frame.id, sideways: sideways)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.x, y: frame.y)
                }
                if let bar = layout.appBar {
                    // While typing, the ••• menu lives at the row's right end, right above the keyboard.
                    AppSwitcherBar(paneID: 0, onOpenApp: openApp, menu: typing ? AnyView(controls) : nil)
                        .frame(width: bar.width, height: bar.height)
                        .offset(x: bar.x, y: bar.y)
                }
                if let keyboard = layout.keyboard {
                    LaptopKeyboard { model.send($0, pane: 0) }
                        .frame(width: keyboard.width, height: keyboard.height)
                        .offset(x: keyboard.x, y: keyboard.y)
                }
                // Paused while the app list is open, so its search field keeps the keyboard.
                KeyCatcher(isActive: Binding(get: { keyboardUp && !openingApp }, set: { keyboardUp = $0 }),
                           windowBox: windowBox) { model.sendKey($0) }
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
            }
            .onAppear {
                screenSize = geo.size
                relayout(layout, size: geo.size, fill: fillScreen)
            }
            .onChange(of: geo.size) { _, size in screenSize = size }
            .onChange(of: layout) { _, new in relayout(new, size: geo.size, fill: fillScreen) }
            .onChange(of: fillScreen) { _, fill in relayout(layout, size: geo.size, fill: fill) }
            // Opening the phone switches to Laptop, which has its own keyboard: put the system
            // keyboard away, or it stays up over the laptop keyboard and app row.
            .onChange(of: laptopShowing) { _, showing in if showing { keyboardUp = false } }
        }
        // The system keyboard floats over the video rather than shrinking it, which would restart the streams.
        .ignoresSafeArea(.keyboard)
        .ignoresSafeArea(.container, edges: fillScreen || foldedLaptop(screenSize) ? .all : [])
        .background(Color.black.ignoresSafeArea())
        .overlay {
            // While open to pairing: always before the first Mac pairs, or when asked for.
            if model.pairingPrompt != nil || model.pairRequested || (!model.isConnected && model.pairing.state != .closed) {
                PairingCard()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            if !openingApp { keyboardTop = Self.keyboardTop(note, in: windowBox.window) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            if !openingApp { keyboardTop = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            // The system put the keyboard away (swipe down, hide key): go back to the normal layout.
            if !openingApp { keyboardUp = false }
        }
        // Bottom right (top right in Laptop); while typing it's at the end of the app row instead.
        .overlay(alignment: laptopShowing ? .topTrailing : .bottomTrailing) {
            if !typing { controls }
        }
        .sheet(isPresented: $openingApp, onDismiss: {
            // Back to typing if that's where the list was opened from.
            keyboardUp = resumeTyping || keyboardUp
            resumeTyping = false
        }) {
            OpenAppSheet(paneID: targetPane)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $renaming) {
            RenameSheet(current: model.deviceName) { model.rename($0) }
        }
        .alert("Forget \(DeviceNaming.display(forgetting?.name, fallback: "this Mac"))?", isPresented: Binding(get: { forgetting != nil },
                                                                              set: { if !$0 { forgetting = nil } })) {
            Button("Forget", role: .destructive) {
                if let mac = forgetting { model.forget(mac) }
                forgetting = nil
            }
            Button("Cancel", role: .cancel) { forgetting = nil }
        } message: {
            Text("It won't be able to connect until you pair it again.")
        }
        .alert("Pairing stopped", isPresented: Binding(get: { model.pairingAlert != nil },
                                                       set: { if !$0 { model.pairingAlert = nil } })) {
            Button("OK", role: .cancel) { model.pairingAlert = nil }
        } message: {
            Text(model.pairingAlert ?? "")
        }
    }

    /// The keyboard's top edge in this view's window coordinates (SwiftUI's global space), or nil if
    /// it's off screen. The notification gives the frame in screen coordinates, which on a phone with
    /// two screens (or in a resized window) aren't the window's, so convert rather than subtract.
    private static func keyboardTop(_ note: Notification, in window: UIWindow?) -> CGFloat? {
        guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window else { return nil }
        let local = window.convert(end, from: window.screen.coordinateSpace)
        return local.minY < window.bounds.maxY - 1 ? local.minY : nil
    }

    @ViewBuilder
    private func pane(_ id: Int, sideways: Bool = false) -> some View {
        ZStack(alignment: .top) {
            PaneVideo(renderer: model.renderers[id], sideways: sideways) { model.send($0, pane: id) }
            if let title = model.titles[id] {
                TitleChip(title: title)
            } else if model.isConnected {
                WindowPicker(paneID: id) {
                    model.focusedPane = id
                    openApp()
                }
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
                 ? "Open Screenshare on your Mac and pair with “\(DeviceNaming.isolated(model.deviceName))”."
                 : "Keep Screenshare running on your Mac. It connects to this phone by itself.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    /// Picks which Mac window each pane shows, from the phone.
    private var windowMenu: some View {
        Menu {
            let panes = model.paneIDs
            ForEach(panes, id: \.self) { pane in
                Section(panes.count > 1 ? (pane == 0 ? "First side" : "Second side") : "") {
                    ForEach(model.windowList, id: \.id) { window in
                        let label = WindowSwitcher.label(for: window, in: model.windowList)
                        Button {
                            model.showWindow(window.id, on: pane)
                        } label: {
                            if window.pane == pane {
                                Label(label.title.map { "\(label.app) — \($0)" } ?? label.app, systemImage: "checkmark")
                            } else {
                                Text(label.title.map { "\(label.app) — \($0)" } ?? label.app)
                            }
                        }
                    }
                }
            }
        } label: {
            Label("Window", systemImage: "macwindow.on.rectangle")
        }
    }

    private var controls: some View {
        Menu {
            Picker("Layout", selection: $preferenceRaw) {
                Label("Automatic", systemImage: "rectangle.split.2x1").tag(LayoutPreference.automatic.rawValue)
                Label("One window", systemImage: "rectangle").tag(LayoutPreference.single.rawValue)
                Label("Two windows", systemImage: "rectangle.split.2x1.fill").tag(LayoutPreference.split.rawValue)
                Label("Span when unfolded", systemImage: "arrow.left.and.right.square").tag(LayoutPreference.span.rawValue)
                Label("Laptop (when open; one window when folded)", systemImage: "laptopcomputer").tag(LayoutPreference.laptop.rawValue)
            }
            if model.isConnected, !model.windowList.isEmpty {
                windowMenu
            }
            if model.isConnected {
                Button(action: openApp) {
                    Label("Open an app…", systemImage: "plus.app")
                }
            }
            Toggle(isOn: $fillScreen) {
                Label("Fill screen", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            if !laptopShowing {
                Button {
                    keyboardUp.toggle()
                } label: {
                    Label(keyboardUp ? "Hide keyboard" : "Keyboard", systemImage: "keyboard")
                }
            }
            Button {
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
                    // Two Macs with the same name get an ID suffix, so the right one is forgotten.
                    // Labels are cleaned and isolated (`DeviceNaming.labels`).
                    let labels = DeviceNaming.labels(model.pairedMacs.map { (id: $0.id, name: $0.name) })
                    ForEach(Array(zip(model.pairedMacs, labels)), id: \.0.id) { mac, label in
                        Button(role: .destructive) {
                            forgetting = mac
                        } label: {
                            Label(model.connectedMac?.id == mac.id ? "Forget this Mac (\(label))" : "Forget \(label)",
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
                .opacity(fillScreen ? 0.4 : 0.7)
        }
        .padding(10)
    }
}

/// Renaming the phone (R8-1): shows the name the Mac will see as the user types, says when
/// characters were removed or the name was shortened, and won't save a name that cleans to nothing.
/// Each note and error is announced to VoiceOver when it appears.
private struct RenameSheet: View {
    let current: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var typed: String
    @FocusState private var focused: Bool

    init(current: String, save: @escaping (String) -> Void) {
        self.current = current
        self.save = save
        _typed = State(initialValue: current)
    }

    private var preview: DeviceNaming.RenamePreview { DeviceNaming.renamePreview(typed, current: current) }

    private var error: String? {
        guard preview.outcome == .invalid else { return nil }
        return preview.isBlank ? "Enter a name. The phone keeps its name \(DeviceNaming.isolated(current))."
            : "None of these characters can be shown. The phone keeps its name \(DeviceNaming.isolated(current))."
    }

    /// The notes or error on screen. VoiceOver hears about it when it changes (not on every
    /// keystroke), with the name that will be used.
    private var notices: [String] { error.map { [$0] } ?? preview.notes }

    private var announcement: String {
        if let error { return error }
        guard let name = preview.name else { return "" }
        return (["Shows on your Mac as \(DeviceNaming.isolated(name))."] + preview.notes).joined(separator: " ")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $typed)
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit(commit)
                        .accessibilityHint("This is the name your Mac shows in its list of phones.")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let error {
                            Label(error, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.red)
                        } else {
                            if let name = preview.name, name != typed.trimmingCharacters(in: .whitespaces) {
                                Text("Shows on your Mac as: \(DeviceNaming.isolated(name))")
                            }
                            ForEach(preview.notes, id: \.self) { Text($0) }
                            if preview.outcome == .unchanged {
                                Text("That's already this phone's name.")
                            } else if preview.notes.isEmpty {
                                Text("This is the name your Mac shows in its list of phones.")
                            }
                        }
                    }
                    // Read as one element; changes are announced below.
                    .accessibilityElement(children: .combine)
                }
            }
            .navigationTitle("Rename this phone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: commit).disabled(preview.outcome == .invalid)
                }
            }
            .onAppear { focused = true }
            .onChange(of: notices) { _, new in
                guard !new.isEmpty, !announcement.isEmpty else { return }
                AccessibilityNotification.Announcement(announcement).post()
            }
        }
        .presentationDetents([.medium])
    }

    private func commit() {
        switch preview.outcome {
        case .invalid:
            // Keep the old name and say why (the error is already on screen).
            if let error { AccessibilityNotification.Announcement(error).post() }
        case .unchanged:
            dismiss()
        case .changed:
            if let name = preview.name { save(name) }
            dismiss()
        }
    }
}

/// Pairing: waiting for a Mac, then the code to compare with the Mac's and Match / Doesn't match,
/// or how long until pairing opens again after failed pairings.
private struct PairingCard: View {
    @EnvironmentObject private var model: ReceiverModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.laptopcomputer").font(.system(size: 36, weight: .light))
                .accessibilityHidden(true)
            if let prompt = model.pairingPrompt {
                if let sas = prompt.sas {
                    Text("Does \(prompt.macName) show this code?").font(.headline).multilineTextAlignment(.center)
                    Text(PairingCode.display(sas))
                        .font(.system(size: 44, weight: .semibold, design: .monospaced))
                        .accessibilityLabel("Pairing code \(PairingCode.spoken(sas))")
                    if prompt.confirmedHere {
                        ProgressView()
                        Text("Now click Match on your Mac.")
                            .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("Cancel") { model.rejectPairing() }
                            .accessibilityLabel("Cancel pairing")
                    } else {
                        Text("Only tap Match if the codes are exactly the same.")
                            .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button("Doesn't match", role: .destructive) { model.rejectPairing(mismatch: true) }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Codes don't match")
                                .accessibilityHint("Stops pairing.")
                            Button("Match") { model.confirmPairing() }
                                .buttonStyle(.borderedProminent)
                                .accessibilityLabel("Codes match")
                                .accessibilityHint("Pairs only if your Mac shows exactly the same code.")
                        }
                    }
                } else {
                    ProgressView()
                    Text("Connecting to \(prompt.macName)…").font(.callout).foregroundStyle(.secondary)
                }
            } else {
                switch model.pairing.state {
                case .open:
                    Text("Ready to pair").font(.headline)
                    Text("In Screenshare on your Mac, click Pair… next to “\(DeviceNaming.isolated(model.deviceName)) \(String(DeviceNaming.separator)) \(model.phoneID.prefix(NearbyList.minimumSuffixLength))…”. Both screens will show a code to compare.")
                        .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    // The Mac shows the start of this ID after the name, so a phone nearby with the
                    // same name can't be mistaken for this one.
                    Text("This phone's ID: \(DeviceNaming.groupedID(model.phoneID))")
                        .font(.caption.monospaced()).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        .accessibilityLabel("This phone's ID starts \(model.phoneID.prefix(8).map(String.init).joined(separator: " "))")
                case .lockedOut(let until):
                    Text("Pairing paused").font(.headline)
                    Text("Pairing failed too often. You can try again in \(Text(until, style: .relative)).")
                        .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
                case .closed:
                    ProgressView()
                }
                if model.pairRequested {
                    Button("Cancel") { model.cancelPairing() }
                }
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
