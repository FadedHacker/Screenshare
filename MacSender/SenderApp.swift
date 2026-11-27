import ScreenCaptureKit
import ScreenshareKit
import SwiftUI

@main
struct SenderApp: App {
    @StateObject private var model = SenderModel()

    var body: some Scene {
        MenuBarExtra("Screenshare", systemImage: "iphone.and.arrow.forward") {
            SenderMenu()
                .environmentObject(model)
                .task { model.start() }
        }
        .menuBarExtraStyle(.window)
    }
}

struct SenderMenu: View {
    @EnvironmentObject private var model: SenderModel
    /// The unpaired phone whose code is being typed.
    @State private var pairingWith: String?
    @State private var code = ""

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
            if let name = model.reconnect?.phone, model.connectingName == nil {
                HStack {
                    Text("Reconnects to \(name) when it's back.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Forget") { model.disconnect() }.font(.caption)
                }
            }
            ForEach(model.phones) { phone in
                phoneRow(phone)
            }
            // A phone that vanished from the list while connecting can still be cancelled.
            if let name = model.connectingName, !model.phones.contains(where: { $0.name == name }) {
                HStack {
                    Text("Connecting to \(name)…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.cancelConnect() }
                }
            }
        }
    }

    @ViewBuilder
    private func phoneRow(_ phone: Phone) -> some View {
        let paired = model.pairedPhone(phone)
        HStack {
            Image(systemName: paired != nil ? "iphone" : "iphone.slash")
            Text(phone.name)
            Spacer()
            if model.connectingName == phone.name {
                ProgressView().controlSize(.small)
                Text(paired != nil ? "Connecting…" : "Pairing…").foregroundStyle(.secondary)
                Button("Cancel") { model.cancelConnect() }
            } else if let problem = model.incompatibility(phone) {
                Text(problem).font(.caption).foregroundStyle(.secondary)
            } else if paired != nil {
                Button("Connect") { model.connect(phone) }
                    .disabled(model.isConnecting)
            } else if phone.advert?.pairingSalt != nil {
                Button("Pair…") {
                    pairingWith = phone.name
                    code = ""
                    model.errorMessage = nil
                }
                .disabled(model.isConnecting || pairingWith == phone.name)
            } else {
                Text("Not paired").font(.caption).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            if let paired {
                Button("Forget This Phone") { model.forget(phoneID: paired.id) }
            }
        }
        if paired == nil, model.incompatibility(phone) == nil, model.connectingName != phone.name {
            if pairingWith == phone.name, phone.advert?.pairingSalt != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Type the code shown on \(phone.name).").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("123 456", text: $code)
                            .font(.system(.title3, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                            .onSubmit { submitCode(phone) }
                        Button("Pair") { submitCode(phone) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(PairingCode.normalize(code) == nil)
                        Button("Cancel") { pairingWith = nil }
                    }
                }
                .padding(.leading, 24)
            } else if phone.advert?.pairingSalt == nil {
                Text("To pair, tap ••• › Pair a new Mac on the phone.")
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 24)
            }
        }
    }

    private func submitCode(_ phone: Phone) {
        guard PairingCode.normalize(code) != nil else { return }
        model.pair(phone, code: code)
        code = ""
        pairingWith = nil
    }

    private func connected(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "iphone.radiowaves.left.and.right").foregroundStyle(.green)
                Text(name).bold()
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
