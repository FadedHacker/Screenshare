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
    /// Which connection is current and how far it got (see `LinkState`).
    @Published private(set) var link = LinkState()
    @Published private(set) var posture: Posture = .single
    @Published private(set) var panes: [PaneInfo] = []
    @Published private(set) var windows: [SCWindow] = []
    @Published private(set) var assignments: [Int: CGWindowID] = [:]
    @Published private(set) var hasScreenRecording = CGPreflightScreenCaptureAccess()
    @Published private(set) var hasAccessibility = WindowControl.isTrusted
    @Published var errorMessage: String?
    /// Above 1 makes shared windows smaller on the Mac, so their text is bigger on the phone.
    @Published var textScale = SenderModel.savedTextScale {
        didSet { UserDefaults.standard.set(textScale, forKey: Self.textScaleKey) }
    }
    @Published var fps = 60 {
        didSet { if fps != oldValue { restartAll() } }
    }
    /// Set after a phone dropped off unexpectedly: it's reconnected, and its windows put back,
    /// when it shows up again (e.g. after the phone is unlocked).
    @Published private(set) var reconnect: Reconnect?

    var connectedName: String? { link.deviceName }
    var connectingName: String? { link.isConnecting ? link.peer : nil }
    var isConnecting: Bool { link.isConnecting }

    struct Reconnect {
        let phone: String
        let assignments: [Int: CGWindowID]
        var backoff = Backoff(initial: 1, maximum: 15)
        var tries = 0
    }

    private let netQueue = DispatchQueue(label: "net", qos: .userInteractive)
    private var browser: NWBrowser?
    private var connection: PeerConnection?
    private var active: [Int: ActiveStream] = [:]
    private var reconnectTask: Task<Void, Never>?
    private var terminateObserver: NSObjectProtocol?

    /// After this many quick retries, wait for the phone to show up again instead.
    private static let maxQuickReconnects = 5
    private static let textScaleKey = "textScale"
    private static var savedTextScale: Double {
        let v = UserDefaults.standard.double(forKey: textScaleKey)
        return v > 0 ? v : 1
    }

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
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: bonjourServiceType, domain: nil), using: PeerConnection.parameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> Phone? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return Phone(name: name, endpoint: result.endpoint)
            }.sorted { $0.name < $1.name }
            Task { @MainActor in self?.phonesChanged(found) }
        }
        browser.start(queue: netQueue)
        self.browser = browser
        // Put shared windows back to their own size however the app quits.
        terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                                   object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.disconnect() }
        }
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
        // Connecting by hand to the phone that dropped off still puts its windows back.
        if reconnect?.phone != phone.name { reconnect = nil }
        reconnectTask?.cancel()
        errorMessage = nil
        open(phone)
    }

    /// Stops a connect that hasn't finished.
    func cancelConnect() {
        disconnect()
    }

    /// The user is done: close the link and forget about reconnecting.
    func disconnect() {
        reconnect = nil
        reconnectTask?.cancel()
        closeCurrent(notify: true)
    }

    private func open(_ phone: Phone) {
        closeCurrent(notify: true)
        let token = link.begin(peer: phone.name)
        let connection = PeerConnection(endpoint: phone.endpoint, queue: netQueue)
        // Every callback carries its connection's token, so a late close or packet from an
        // older connection can't touch this one.
        connection.onState = { [weak self, weak connection] state in
            let failure = connection?.failure
            Task { @MainActor in self?.connectionChanged(state, token: token, failure: failure) }
        }
        connection.onPacket = { [weak self] packet in
            Task { @MainActor in self?.handle(packet, token: token) }
        }
        self.connection = connection
        connection.start()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkState.connectTimeout))
            self?.checkTimeout(token)
        }
    }

    /// Stops every stream and closes the current connection, if any.
    private func closeCurrent(notify: Bool) {
        for id in Array(active.keys) { stopStream(pane: id, notify: notify) }
        assignments = [:]
        connection?.close()
        connection = nil
        link.reset()
        panes = []
    }

    private func connectionChanged(_ state: PeerConnection.State, token: Int, failure: String?) {
        guard state == .closed, link.isCurrent(token), let peer = link.peer else { return }
        if link.deviceName != nil {
            // It was working: remember the windows and reconnect when the phone comes back.
            reconnect = Reconnect(phone: peer, assignments: assignments)
        } else if reconnect == nil {
            errorMessage = "Couldn't connect to \(peer)." + (failure.map { " \($0)" } ?? "")
        }
        for id in Array(active.keys) { stopStream(pane: id, notify: false) }
        assignments = [:]
        connection = nil
        link.closed(token)
        panes = []
        scheduleReconnect()
    }

    private func checkTimeout(_ token: Int) {
        let peer = link.peer ?? "The phone"
        guard link.timedOut(token) else { return }
        connection?.close()
        connection = nil
        if reconnect == nil {
            errorMessage = "\(peer) didn't answer. Check that Screenshare is open on the phone, then try again."
        }
        scheduleReconnect()
    }

    private func phonesChanged(_ found: [Phone]) {
        let appeared = Set(found.map(\.name)).subtracting(phones.map(\.name))
        phones = found
        // The phone that dropped off is back (unlocked, back on Wi-Fi): reconnect right away.
        if var r = reconnect, appeared.contains(r.phone), link.phase == .idle,
           let phone = found.first(where: { $0.name == r.phone }) {
            r.backoff.reset()
            r.tries = 0
            reconnect = r
            reconnectTask?.cancel()
            open(phone)
        }
    }

    private func scheduleReconnect() {
        guard var r = reconnect, r.tries < Self.maxQuickReconnects else { return }
        let delay = r.backoff.next()
        r.tries += 1
        reconnect = r
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let r = self.reconnect, self.link.phase == .idle,
                  let phone = self.phones.first(where: { $0.name == r.phone }) else { return }
            self.open(phone)
        }
    }

    private func handle(_ packet: Packet, token: Int) {
        guard link.isCurrent(token), case .control(let message) = packet else { return }
        switch message {
        case .hello(let hello):
            switch ProtocolCompatibility.check(peer: hello.protocolVersion) {
            case .compatible:
                break
            case .peerTooOld:
                errorMessage = "Update Screenshare on \(hello.deviceName) to connect to this Mac."
                disconnect()
                return
            case .peerTooNew:
                errorMessage = "\(hello.deviceName) has a newer Screenshare. Update Screenshare on this Mac."
                disconnect()
                return
            }
            guard link.established(token, deviceName: hello.deviceName) else { return }
            let restore = reconnect?.assignments ?? [:]
            reconnect = nil
            reconnectTask?.cancel()
            if restore.isEmpty {
                apply(posture: hello.posture, panes: hello.panes)
            } else {
                // Put the windows back once the window list is fresh.
                assignments = restore
                posture = hello.posture
                panes = InputSanitizer.validPanes(hello.panes)
                Task {
                    await refreshWindows()
                    guard link.isCurrent(token) else { return }
                    apply(posture: posture, panes: panes)
                }
            }
        case .layout(let posture, let panes):
            guard link.deviceName != nil else { return }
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
        let newPanes = InputSanitizer.validPanes(newPanes)
        let old = assignments
        self.posture = posture
        self.panes = newPanes
        for id in Array(active.keys) { stopStream(pane: id, notify: false) }
        assignments = Assignments.carry(old, to: newPanes.map(\.id), existing: Set(windows.map(\.windowID)))
        for pane in assignments.keys.sorted() { startStream(pane: pane) }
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
            let size = StreamTuning.windowSize(for: pane, textScale: textScale,
                                               hostScale: WindowControl.backingScale(for: stream.control?.frame))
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
            let size = StreamTuning.windowSize(for: pane, textScale: textScale,
                                               hostScale: WindowControl.backingScale(for: window.frame))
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
        // Don't leave a button held on the Mac if this stops in the middle of a drag.
        stream.injector.releaseAll()
        stream.streamer.stop()
        stream.control?.restore()
        if notify, let connection {
            netQueue.async { connection.send(.control(.streamStopped(paneID: paneID))) }
        }
    }
}
