import ScreenCaptureKit
import ScreenshareKit
import SwiftUI

/// Owns the model and starts it at launch, so the Mac looks for (and connects to) the paired
/// phone right away, without the menu having to be opened first.
@MainActor
final class SenderAppDelegate: NSObject, NSApplicationDelegate {
    let model = SenderModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
    }
}

@main
struct SenderApp: App {
    @NSApplicationDelegateAdaptor(SenderAppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("Screenshare", systemImage: "iphone.and.arrow.forward") {
            SenderMenu()
                .environmentObject(delegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct SenderMenu: View {
    @EnvironmentObject private var model: SenderModel
    @AppStorage(DebugLog.defaultsKey) private var debugLog = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Screenshare").font(.headline)

            if !model.hasScreenRecording || !model.hasAccessibility {
                permissions
                Divider()
            }

            if let name = model.connectedName {
                connected(name)
            } else {
                phoneList
            }

            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
                    .onTapGesture { model.errorMessage = nil }
            }

            Divider()
            HStack {
                Toggle("Save debug info", isOn: $debugLog)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .help("Writes a log and the frames sent to the phone to ~/Library/Logs/Screenshare")
                    .onChange(of: debugLog) { _, on in
                        if on { DebugLog.log("debug log on, \(model.connectedName.map { "connected to \($0)" } ?? "not connected")") }
                    }
                if debugLog {
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([DebugLog.folder]) }
                        .font(.caption)
                }
                Spacer()
                Button("Quit") {
                    // Put shared windows back to their own size first.
                    model.disconnect()
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
        .onAppear { model.refreshPermissions() }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Permissions").font(.subheadline.bold())
            permissionRow("Screen Recording", granted: model.hasScreenRecording, action: model.requestScreenRecording)
            permissionRow("Accessibility (resize windows, touch input)", granted: model.hasAccessibility, action: model.requestAccessibility)
        }
    }

    private func permissionRow(_ title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(granted ? .green : .orange)
            Text(title).font(.callout)
            Spacer()
            if !granted { Button("Allow", action: action) }
        }
    }

    private var phoneList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Phones nearby").font(.subheadline.bold())
            if model.phones.isEmpty {
                Text("Open Screenshare on your phone. It shows up here when it's on the same Wi-Fi or nearby.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let id = model.reconnect?.phoneID, model.connectingID == nil {
                HStack {
                    Text("Reconnects to \(model.savedName(id)) when it's back.").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Forget") { model.disconnect() }.font(.caption)
                }
            }
            let listing = model.phoneListing
            ForEach(listing.rows) { row in
                phoneRow(row)
            }
            if listing.hidden > 0 {
                // Just a count: nothing to click, so a flood of fakes can't be acted on from here.
                Text("+\(listing.hidden) more nearby").font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("\(listing.hidden) more phones nearby, not shown")
            }
            // A phone that vanished from the list while connecting can still be cancelled.
            if let id = model.connectingID, !listing.rows.contains(where: { $0.phone.phoneID == id }) {
                HStack {
                    Text("Connecting to \(model.savedName(id))…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.cancelConnect() }
                }
            }
        }
    }

    @ViewBuilder
    private func phoneRow(_ item: PhoneRow) -> some View {
        let phone = item.phone
        let paired = model.pairedPhone(phone)
        let isPairingThis = model.pairingState.map { $0.phoneID == phone.phoneID } ?? false
        let isConnectingThis = model.connectingID != nil && model.connectingID == phone.phoneID
        HStack {
            Image(systemName: paired != nil ? "iphone" : "iphone.slash")
            // Names are only labels (anyone can advertise any name): the "Paired" badge and the ID
            // suffix tell same-name phones apart, and are never truncated. The name is already
            // through `DeviceNaming.clean` (no controls, bidi, line breaks or "·") and is isolated so
            // it can't reorder what follows. VoiceOver gets the name as the label and the state
            // ("not paired, ID 3 f a 2" / "paired") as a separate value, never one string.
            HStack {
                Text(DeviceNaming.isolated(item.row.name)).lineLimit(1).truncationMode(.middle)
                if let suffix = item.row.idSuffix {
                    Text(verbatim: "\(DeviceNaming.separator) \(suffix)").font(.caption.monospaced()).foregroundStyle(.secondary)
                        .fixedSize().layoutPriority(1)
                }
                if item.row.isPaired {
                    Text("Paired").font(.caption2.bold()).foregroundStyle(.green)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .overlay(Capsule().stroke(.green.opacity(0.6)))
                        .fixedSize().layoutPriority(1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: item.row.accessibilityName))
            .accessibilityValue(Text(verbatim: item.row.accessibilityValue))
            Spacer()
            if isPairingThis {
                Text("Pairing…").foregroundStyle(.secondary)
            } else if isConnectingThis {
                ProgressView().controlSize(.small)
                Text(paired != nil ? "Connecting…" : "Pairing…").foregroundStyle(.secondary)
                Button("Cancel") { model.cancelConnect() }
            } else if let problem = model.incompatibility(phone) {
                Text(problem).font(.caption).foregroundStyle(.secondary)
            } else if paired != nil {
                Button("Connect") { model.connect(phone) }
                    .disabled(model.isConnecting)
            } else if phone.advert?.pairable == true {
                Button("Pair…") { model.pair(phone) }
                    .disabled(model.isConnecting || model.pairingState != nil)
                    .accessibilityHint("Shows a code to compare with the one on this phone.")
            } else {
                Text("Not paired").font(.caption).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            if let paired {
                Button("Forget This Phone") { model.forget(phoneID: paired.id) }
            }
        }
        if let pairing = model.pairingState, isPairingThis {
            pairingPanel(pairing)
        } else if paired == nil, model.incompatibility(phone) == nil, !isConnectingThis,
                  phone.advert?.pairable != true {
            Text("To pair, tap ••• › Pair a new Mac on the phone.")
                .font(.caption).foregroundStyle(.secondary).padding(.leading, 24)
        }
    }

    /// The code to compare with the phone's, and Match / Doesn't match.
    @ViewBuilder
    private func pairingPanel(_ pairing: SenderModel.PairingUI) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let sas = pairing.sas {
                Text(verbatim: "Does \(pairing.phone) show this code?").font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel(Text(verbatim: "Does \(pairing.accessibilityName) show this code?"))
                    .accessibilityValue(Text(verbatim: pairing.accessibilityID))
                Text(PairingCode.display(sas))
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .accessibilityLabel("Pairing code \(PairingCode.spoken(sas))")
                if pairing.confirmedHere {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Now tap Match on the phone.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { model.rejectPairing(mismatch: false) }
                            .accessibilityLabel("Cancel pairing")
                    }
                } else {
                    HStack {
                        Button("Match") { model.confirmPairing() }
                            .keyboardShortcut(.defaultAction)
                            .accessibilityLabel("Codes match")
                            .accessibilityHint("Pairs only if the phone shows exactly the same code.")
                        Button("Doesn't match", role: .destructive) { model.rejectPairing(mismatch: true) }
                            .accessibilityLabel("Codes don't match")
                            .accessibilityHint("Stops pairing.")
                    }
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(verbatim: "Connecting to \(pairing.phone)…").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel(Text(verbatim: "Connecting to \(pairing.accessibilityName)…"))
                        .accessibilityValue(Text(verbatim: pairing.accessibilityID))
                    Spacer()
                    Button("Cancel") { model.rejectPairing(mismatch: false) }
                        .accessibilityLabel("Cancel pairing")
                }
            }
        }
        .padding(.leading, 24)
        .accessibilityElement(children: .contain)
    }

    private func connected(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "iphone.radiowaves.left.and.right").foregroundStyle(.green)
                Text(verbatim: name).bold() // cleaned and isolated hello / saved name
                Text(postureLabel).foregroundStyle(.secondary)
                Spacer()
                Button("Disconnect") { model.disconnect() }
            }
            if let id = model.currentPhoneID {
                HStack {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary)
                    Text("Paired · encrypted").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Forget This Phone") { model.forget(phoneID: id) }.font(.caption)
                }
            }

            ForEach(model.panes, id: \.id) { pane in
                paneRow(pane)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Text size on phone").font(.caption).foregroundStyle(.secondary)
                Slider(value: $model.textScale, in: 0.7...1.6, step: 0.05, onEditingChanged: { editing in
                    if !editing { model.applyTextScale() }
                })
            }

            Picker("Frame rate", selection: $model.fps) {
                Text("30").tag(30)
                Text("60").tag(60)
                Text("120").tag(120)
            }
            .pickerStyle(.segmented)
        }
    }

    private var postureLabel: String {
        switch model.posture {
        case .single: return "Folded"
        case .split: return "Unfolded · 2 windows"
        case .span: return "Unfolded · 1 window"
        case .laptop: return "Laptop · keyboard below"
        }
    }

    private func paneRow(_ pane: PaneInfo) -> some View {
        let current = model.windows.first { $0.windowID == model.assignments[pane.id] }
        return HStack {
            Text(paneName(pane)).font(.callout).frame(width: 70, alignment: .leading)
            Menu(current.map(windowLabel) ?? "Choose a window…") {
                ForEach(model.windows, id: \.windowID) { window in
                    Button(windowLabel(window)) { model.assign(window, to: pane.id) }
                }
                Divider()
                Button("Refresh list") { Task { await model.refreshWindows() } }
                if current != nil {
                    Button("Stop sharing") { model.assign(nil, to: pane.id) }
                }
            }
        }
        .onAppear { Task { await model.refreshWindows() } }
    }

    private func paneName(_ pane: PaneInfo) -> String {
        guard model.panes.count > 1 else { return "Screen" }
        // Halves of a wide display are taller than they are wide, and sit side by side.
        let sideBySide = pane.pointWidth < pane.pointHeight
        if pane.id == 0 { return sideBySide ? "Left" : "Top" }
        return sideBySide ? "Right" : "Bottom"
    }

    private func windowLabel(_ window: SCWindow) -> String {
        let app = window.owningApplication?.applicationName ?? "Window"
        guard let title = window.title, !title.isEmpty else { return app }
        return "\(app) — \(title.prefix(40))"
    }
}
