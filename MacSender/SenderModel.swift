import AppKit
import Network
import ScreenCaptureKit
import ScreenshareKit

struct Phone: Identifiable, Hashable {
    let name: String
    let endpoint: NWEndpoint
    var id: String { name }
}

@MainActor
final class SenderModel: ObservableObject {
    @Published private(set) var phones: [Phone] = []
    @Published private(set) var connectedName: String?
    @Published private(set) var isConnecting = false
    @Published private(set) var posture: Posture = .single
    @Published private(set) var panes: [PaneInfo] = []
    @Published private(set) var windows: [SCWindow] = []
    @Published private(set) var assignments: [Int: CGWindowID] = [:]
    @Published private(set) var hasScreenRecording = CGPreflightScreenCaptureAccess()
    @Published private(set) var hasAccessibility = WindowControl.isTrusted
    @Published var errorMessage: String?
    /// Above 1 makes shared windows smaller on the Mac, so their text is bigger on the phone.
    @Published var textScale = 1.0
    @Published var fps = 60 {
        didSet { if fps != oldValue { restartAll() } }
    }

    private let netQueue = DispatchQueue(label: "net", qos: .userInteractive)
    private var browser: NWBrowser?
    private var connection: PeerConnection?
    private var active: [Int: ActiveStream] = [:]

    private struct ActiveStream {
        let streamer: WindowStreamer
        let control: WindowControl?
        let injector = InputInjector()
    }

    /// In fill mode, the centered part of the window with the pane's shape, in window points.
    private static func crop(for pane: PaneInfo, windowFrame: CGRect?) -> CGRect? {
        guard pane.fill, let frame = windowFrame, pane.pointHeight > 0 else { return nil }
        let c = StreamTuning.centerCrop(content: (Double(frame.width), Double(frame.height)),
                                        aspect: pane.pointWidth / pane.pointHeight)
        return CGRect(x: c.x, y: c.y, width: c.width, height: c.height)
    }

    func start() {
        let browser = NWBrowser(for: .bonjour(type: bonjourServiceType, domain: nil), using: PeerConnection.parameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> Phone? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return Phone(name: name, endpoint: result.endpoint)
            }.sorted { $0.name < $1.name }
            Task { @MainActor in self?.phones = found }
        }
        browser.start(queue: netQueue)
        self.browser = browser
        Task { await refreshWindows() }
    }

    // MARK: - Permissions

    func refreshPermissions() {
        hasScreenRecording = CGPreflightScreenCaptureAccess()
        hasAccessibility = WindowControl.isTrusted
    }

    func requestScreenRecording() {
        hasScreenRecording = CGRequestScreenCaptureAccess()
    }

    func requestAccessibility() {
        WindowControl.requestTrust()
    }

    // MARK: - Connection

    func connect(_ phone: Phone) {
        disconnect()
        isConnecting = true
        let connection = PeerConnection(endpoint: phone.endpoint, queue: netQueue)
        connection.onState = { [weak self] state in
            Task { @MainActor in self?.connectionChanged(state) }
        }
        connection.onPacket = { [weak self] packet in
            Task { @MainActor in self?.handle(packet) }
        }
        self.connection = connection
        connection.start()
    }

    func disconnect() {
        for id in Array(active.keys) { stopStream(pane: id, notify: true) }
        assignments = [:]
        connection?.close()
        connection = nil
        connectedName = nil
        isConnecting = false
        panes = []
    }

    private func connectionChanged(_ state: PeerConnection.State) {
        if state == .closed {
            for id in Array(active.keys) { stopStream(pane: id, notify: false) }
            assignments = [:]
            connection = nil
            connectedName = nil
            isConnecting = false
            panes = []
        }
    }

    private func handle(_ packet: Packet) {
        guard case .control(let message) = packet else { return }
        switch message {
        case .hello(let hello):
            isConnecting = false
            connectedName = hello.deviceName
            apply(posture: hello.posture, panes: hello.panes)
        case .layout(let posture, let panes):
            apply(posture: posture, panes: panes)
        case .input(let event):
            guard let stream = active[event.paneID], let control = stream.control,
                  let pane = panes.first(where: { $0.id == event.paneID }) else { return }
            stream.injector.handle(event.kind, window: control, pane: pane, crop: stream.streamer.crop)
        case .requestKeyframe(let paneID):
            active[paneID]?.streamer.requestKeyframe()
        case .streamStarted, .streamStopped:
            break
        }
    }

    /// The phone folded, unfolded or rotated: restart every stream at its pane's new size.
    private func apply(posture: Posture, panes newPanes: [PaneInfo]) {
        let old = assignments
        self.posture = posture
        self.panes = newPanes
        for id in Array(active.keys) { stopStream(pane: id, notify: false) }

        var kept: [Int: CGWindowID] = [:]
        let ids = Set(newPanes.map(\.id))
        for (pane, window) in old where ids.contains(pane) { kept[pane] = window }
        // Folding from two panes to one: keep showing the first window.
        if kept.isEmpty, let first = old.sorted(by: { $0.key < $1.key }).first, let pane = newPanes.first {
            kept[pane.id] = first.value
        }
        assignments = kept
        for pane in kept.keys { startStream(pane: pane) }
    }

    // MARK: - Windows

    func refreshWindows() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let me = Bundle.main.bundleIdentifier
            windows = content.windows
                .filter { $0.windowLayer == 0 && !($0.title ?? "").isEmpty && $0.frame.width > 120
                    && $0.owningApplication?.bundleIdentifier != me }
                .sorted { ($0.owningApplication?.applicationName ?? "") < ($1.owningApplication?.applicationName ?? "") }
            hasScreenRecording = true
        } catch {
            hasScreenRecording = CGPreflightScreenCaptureAccess()
            errorMessage = "Can't list windows. Allow Screen Recording in System Settings › Privacy & Security."
        }
    }

    func assign(_ window: SCWindow?, to paneID: Int) {
        stopStream(pane: paneID, notify: window == nil)
        if let window {
            // A window can only be on one pane at a time.
            for (pane, id) in assignments where id == window.windowID && pane != paneID {
                stopStream(pane: pane, notify: true)
                assignments[pane] = nil
            }
            assignments[paneID] = window.windowID
            startStream(pane: paneID)
        } else {
            assignments[paneID] = nil
        }
    }

    func applyTextScale() {
        for (paneID, stream) in active {
            guard let pane = panes.first(where: { $0.id == paneID }) else { continue }
            let size = StreamTuning.windowSize(for: pane, textScale: textScale)
            let frame = stream.control?.resize(to: CGSize(width: size.width, height: size.height))
            if pane.fill { stream.streamer.updateCrop(Self.crop(for: pane, windowFrame: frame)) }
        }
    }

    private func restartAll() {
        for paneID in Array(active.keys) {
            stopStream(pane: paneID, notify: false)
            startStream(pane: paneID)
        }
    }

    private func startStream(pane paneID: Int) {
        guard let connection, let pane = panes.first(where: { $0.id == paneID }),
              let windowID = assignments[paneID],
              let window = windows.first(where: { $0.windowID == windowID }) else { return }

        var control: WindowControl?
        var frame: CGRect? = window.frame
        if let pid = window.owningApplication?.processID {
            control = WindowControl(pid: pid, frame: window.frame)
            let size = StreamTuning.windowSize(for: pane, textScale: textScale)
            frame = control?.resize(to: CGSize(width: size.width, height: size.height)) ?? frame
        }

        let streamer = WindowStreamer(window: window, pane: pane, fps: fps, crop: Self.crop(for: pane, windowFrame: frame))
        let queue = netQueue
        streamer.onPacket = { packet in queue.async { connection.send(packet) } }
        streamer.isCongested = { queue.sync { connection.isCongested } }
        streamer.onStop = { [weak self, weak streamer] error in
            Task { @MainActor in
                guard let self, let streamer, self.active[paneID]?.streamer === streamer else { return }
                if let error { self.errorMessage = error.localizedDescription }
                self.assign(nil, to: paneID)
            }
        }
        active[paneID] = ActiveStream(streamer: streamer, control: control)

        let title = [window.owningApplication?.applicationName, window.title].compactMap { $0 }.joined(separator: " — ")
        queue.async { connection.send(.control(.streamStarted(paneID: paneID, title: title))) }

        Task {
            do {
                try await streamer.start()
            } catch {
                self.errorMessage = error.localizedDescription
                if self.active[paneID]?.streamer === streamer { self.assign(nil, to: paneID) }
            }
        }
    }

    private func stopStream(pane paneID: Int, notify: Bool) {
        guard let stream = active.removeValue(forKey: paneID) else { return }
        stream.streamer.stop()
        stream.control?.restore()
        if notify, let connection {
            netQueue.async { connection.send(.control(.streamStopped(paneID: paneID))) }
        }
    }
}
