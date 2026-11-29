import Network
import ScreenshareKit
import UIKit

@MainActor
final class ReceiverModel: ObservableObject {
    @Published private(set) var isConnected = false
    /// Title of the Mac window on each pane; nil while a pane has nothing assigned.
    @Published private(set) var titles: [Int: String] = [:]
    @Published var focusedPane = 0

    /// One renderer per possible pane. Immutable, so the network queue can read it directly.
    nonisolated let renderers: [PaneRenderer]
    /// The name the Mac shows. Since iOS 16 the system name is just "iPhone", so it gets a short
    /// suffix by default, and the user can rename it.
    @Published private(set) var deviceName: String
    /// Macs that have paired with this phone (names and keys from the Keychain).
    @Published private(set) var pairedMacs: [PairedPeer] = []
    /// Whether the phone is open to pairing, or locked out after failed pairings. The lockout is
    /// kept in UserDefaults so a relaunch doesn't reset it.
    @Published private(set) var pairing = PairingWindow(limiter: LockoutPersistence.loadLimiter()) {
        didSet { if pairing.limiter != oldValue.limiter { LockoutPersistence.save(pairing.limiter) } }
    }
    /// The pairing in progress: which Mac, and the code to compare once it's known.
    @Published private(set) var pairingPrompt: PairingPrompt?
    /// Why the last pairing stopped, shown as an alert.
    @Published var pairingAlert: String?
    /// The user asked to pair another Mac (with none paired, pairing is always open).
    @Published private(set) var pairRequested = false
    /// The Mac on the current connection.
    @Published private(set) var connectedMac: PairedPeer?
    /// The Mac's windows the phone can switch to (laptop posture's app bar), and their apps' icons.
    @Published private(set) var windowList: [SharedWindow] = []
    @Published private(set) var appIcons: [String: UIImage] = [:]
    /// Apps installed on the Mac that can be opened from here (after `requestApps`).
    @Published private(set) var apps: [LaunchableApp] = []

    private let netQueue = DispatchQueue(label: "net", qos: .userInteractive)
    private let store = KeychainPairingStore(service: "com.gagemcgilvra.screenshare.pairing")
    /// This phone's ID. The Mac lists it by this, and shows its start after the name.
    let phoneID: String
    private var listener: NWListener?
    /// The authenticated connection. Others wait in `pending` until their `auth` checks out.
    private var connection: PeerConnection?
    private var pending: [ObjectIdentifier: Pending] = [:]
    /// The one pairing connection (never promoted to a session) and its state machine.
    private var pairingPeer: PeerConnection?
    private var pairingSession: PairingSession?
    private var currentGate = ReceiverGate()
    private var pairingTask: Task<Void, Never>?
    /// Between `start()` and `stop()` (the app is in the foreground).
    private var running = false
    private var posture: Posture = .single
    @Published private(set) var panes: [PaneInfo] = []
    private var listenerBackoff = Backoff(initial: 0.5, maximum: 30)
    private var restartTask: Task<Void, Never>?

    private static let nameKey = "deviceName"
    private static let suffixKey = "deviceNameSuffix"
    /// At most this many connections may be in the handshake at once.
    private static let maxPending = 4

    struct PairingPrompt: Equatable {
        let macName: String
        var sas: String?
        var confirmedHere = false
    }

    private struct Pending {
        let peer: PeerConnection
        var gate = ReceiverGate()
        var exporter: Data?
    }

    init() {
        deviceName = Self.loadName()
        phoneID = store.localID()
        pairedMacs = store.peers()
        renderers = [PaneRenderer(id: 0), PaneRenderer(id: 1)]
        for renderer in renderers {
            let id = renderer.id
            renderer.onNeedKeyframe = { [weak self] in
                Task { @MainActor in self?.send(.requestKeyframe(paneID: id)) }
            }
        }
    }

    // MARK: - Listening

    private static func loadName() -> String {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: nameKey), let name = DeviceNaming.clean(saved) { return name }
        var suffix = defaults.string(forKey: suffixKey) ?? ""
        if suffix.isEmpty {
            suffix = DeviceNaming.randomSuffix()
            defaults.set(suffix, forKey: suffixKey)
        }
        return DeviceNaming.defaultName(systemName: UIDevice.current.name, model: UIDevice.current.model, suffix: suffix)
    }

    /// Renames the phone and advertises it under the new name. The rename sheet shows the cleaned
    /// name (`DeviceNaming.renamePreview`) and only calls this with a valid, different name.
    func rename(_ name: String) {
        guard let name = DeviceNaming.clean(name), name != deviceName else { return }
        UserDefaults.standard.set(name, forKey: Self.nameKey)
        deviceName = name
        stop()
        start()
    }

    func start() {
        running = true
        restartTask?.cancel()
        restartTask = nil
        refreshPairing()
        guard listener == nil else { return }
        do {
            // Each paired Mac's key, plus the public pairing key only while open to pairing.
            var keys = pairedMacs.map { PreSharedKey(key: $0.key, identity: $0.id) }
            if pairing.isOpen {
                keys.append(PreSharedKey(key: PairingCrypto.publicPairingKey, identity: PairingCrypto.pairingIdentity))
            }
            let listener = try NWListener(using: try PeerConnection.parameters(keys: keys))
            let advert = PhoneAdvert(phoneID: phoneID, pairable: pairing.isOpen)
            listener.service = NWListener.Service(name: deviceName, type: bonjourServiceType,
                                                  txtRecord: NWTXTRecord(advert.txt).data)
            listener.newConnectionHandler = { [weak self] nw in
                Task { @MainActor in self?.accept(nw) }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    Task { @MainActor in self?.listenerBackoff.reset() }
                case .failed:
                    Task { @MainActor in
                        guard let listener else { return }
                        self?.listenerFailed(listener)
                    }
                default:
                    break
                }
            }
            listener.start(queue: netQueue)
            self.listener = listener
        } catch {
            self.listener = nil
            scheduleRestart()
        }
    }

    func stop() {
        running = false
        restartTask?.cancel()
        restartTask = nil
        pairingTask?.cancel()
        pairingTask = nil
        listener?.cancel()
        listener = nil
        connection?.close()
        for p in pending.values { p.peer.close() }
        if pairingSession != nil { rejectPairing() }
    }

    /// The set of keys or the TXT record changed: listen again with the new ones. The current
    /// connection stays up.
    private func restartListener() {
        listener?.cancel()
        listener = nil
        if running { start() }
    }

    // MARK: - Pairing

    private var pairingWanted: Bool { pairRequested || pairedMacs.isEmpty }

    /// Opens to pairing so another Mac can pair.
    func pairNewMac() {
        pairRequested = true
        if pairing.open() { restartListener() } else { scheduleTick() }
    }

    func cancelPairing() {
        if pairingSession != nil { rejectPairing() }
        pairRequested = false
        if !pairingWanted, pairing.close() { restartListener() }
    }

    /// The user checked the code on both screens and they're the same.
    func confirmPairing() {
        guard var session = pairingSession else { return }
        let out = session.confirm()
        pairingSession = session
        pairingStepped(out)
    }

    /// The codes differ (or the user cancelled): stop, and tell the Mac.
    func rejectPairing(mismatch: Bool = false) {
        guard var session = pairingSession else { return }
        let out = session.reject()
        pairingSession = session
        endPairing(sending: out.first, alert: mismatch
                   ? "The codes didn't match, so nothing was paired. Someone nearby may be pretending to be your Mac." : nil)
    }

    /// A Mac sent `pairStart`. One pairing at a time; nothing on this connection is trusted.
    private func startPairing(_ p: Pending, start: ControlMessage) {
        pending[ObjectIdentifier(p.peer)] = nil
        guard pairingSession == nil, let exporter = p.exporter else {
            p.peer.close()
            return
        }
        pairingPeer = p.peer
        pairingSession = PairingSession(phoneID: phoneID, phoneName: deviceName, channelBinding: exporter)
        pairingPrompt = PairingPrompt(macName: "your Mac")
        let peer = p.peer
        Task { [weak self, weak peer] in
            try? await Task.sleep(for: .seconds(PairingSession.timeout))
            guard let self, let peer, self.pairingPeer === peer, self.pairingSession?.isFinished == false else { return }
            self.endPairing(sending: .pairReject, alert: "Pairing took too long, so it stopped. Try again.")
        }
        pairingReceived(start)
    }

    private func pairingReceived(_ message: ControlMessage) {
        guard var session = pairingSession else { return }
        let out = session.receive(message)
        pairingSession = session
        pairingStepped(out)
    }

    /// After every step: send what the session says, and show where it is.
    private func pairingStepped(_ out: [ControlMessage]) {
        guard let session = pairingSession, let peer = pairingPeer else { return }
        // Cleaned and isolated (`DeviceNaming`), so the Mac's name can't reorder or break the text around it.
        let name = DeviceNaming.display(session.peerName, fallback: "your Mac")
        switch session.phase {
        case .awaitingStart, .awaitingKey, .awaitingReveal:
            sendPairing(out, on: peer)
            pairingPrompt = PairingPrompt(macName: name)
        case .comparing(let sas, let confirmedHere):
            sendPairing(out, on: peer)
            pairingPrompt = PairingPrompt(macName: name, sas: sas, confirmedHere: confirmedHere)
        case .paired(let mac):
            // Both users confirmed and both tags checked out: only now is anything stored.
            store.save(mac)
            pairedMacs = store.peers()
            // Pairing stays open until this Mac logs in with the new key, in case it missed our
            // tag and has to pair again.
            pairing.paired(macID: mac.id)
            pairRequested = false
            // Leave the connection to the Mac to close once it has our tag; it reconnects with the new key.
            sendPairing(out, on: peer)
            pairingSession = nil
            pairingPrompt = nil
            let closing = peer
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if self?.pairingPeer === closing { self?.pairingPeer = nil }
                closing.close()
            }
            restartListener()
            scheduleTick()
        case .failed(let failure):
            let alert: String?
            switch failure {
            case .rejectedHere:
                alert = nil
            case .rejectedByPeer:
                alert = "Pairing stopped on \(name). If the Mac said the codes didn't match, someone nearby may be pretending to be one of your devices."
            case .badCommitment, .badConfirmation, .badKey, .wrongPeer, .unexpectedMessage:
                alert = "Pairing stopped: \(name) answered in a way a real Mac wouldn't. Someone nearby may be pretending to be your Mac."
            }
            endPairing(sending: out.first, alert: alert)
        }
    }

    private func sendPairing(_ messages: [ControlMessage], on peer: PeerConnection) {
        guard !messages.isEmpty else { return }
        netQueue.async { for m in messages { peer.send(.control(m)) } }
    }

    /// Ends a pairing that didn't finish: send a last message if there is one, close, and count it.
    private func endPairing(sending last: ControlMessage?, alert: String?) {
        guard let peer = pairingPeer else { return }
        pairingPeer = nil
        pairingSession = nil
        pairingPrompt = nil
        netQueue.async {
            if let last { peer.sendAndClose(.control(last)) } else { peer.close() }
        }
        if alert != nil { pairingAlert = alert }
        if pairing.sessionFailed() { restartListener() }
    }

    /// Removes a Mac's key. It has to pair again with a new code; if it's connected, it's disconnected.
    func forget(_ mac: PairedPeer) {
        store.remove(id: mac.id)
        pairedMacs = store.peers()
        if connectedMac?.id == mac.id { connection?.close() }
        restartListener()
    }

    /// Expires codes, ends lockouts and opens pairing when it's wanted, then waits for the next change.
    private func refreshPairing() {
        if pairing.tick(wanted: pairingWanted), listener != nil { restartListener(); return }
        scheduleTick()
    }

    private func scheduleTick() {
        pairingTask?.cancel()
        guard let deadline = pairing.nextDeadline else { return }
        pairingTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.1, deadline.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.refreshPairing()
        }
    }

    /// Restarts a failed listener after a growing delay, so a failure that persists doesn't spin.
    private func listenerFailed(_ failed: NWListener) {
        guard listener === failed else { return }
        failed.cancel()
        listener = nil
        scheduleRestart()
    }

    private func scheduleRestart() {
        let delay = listenerBackoff.next()
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.restartTask = nil
            self.start()
        }
    }

    /// A new connection waits in `pending` until it proves it's a paired Mac (or has the pairing
    /// code). It can't touch the current connection, and its video is ignored, until then.
    private func accept(_ nw: NWConnection) {
        guard pending.count < Self.maxPending else { nw.cancel(); return }
        let peer = PeerConnection(connection: nw, queue: netQueue)
        let renderers = self.renderers
        peer.onState = { [weak self, weak peer] state in
            guard let peer else { return }
            // TLS details can only be read on the network queue.
            let exporter = state == .ready ? peer.exporter() : nil
            Task { @MainActor in self?.peerChanged(peer, state, exporter: exporter) }
        }
        peer.onPacket = { [weak self, weak peer] packet in
            guard let peer else { return }
            switch packet {
            case .videoFormat(let format):
                guard peer.isAuthenticated else { return }
                if renderers.indices.contains(format.paneID) { renderers[format.paneID].setFormat(format) }
            case .videoFrame(let frame):
                guard peer.isAuthenticated else { return }
                if renderers.indices.contains(frame.paneID) { renderers[frame.paneID].enqueue(frame) }
            case .control(let message):
                // Read the exporter here, on the network queue, so `auth` can be checked even if
                // it overtakes the `.ready` hop to the main actor.
                var exporter: Data?
                if case .auth = message { exporter = peer.exporter() }
                Task { @MainActor in self?.handle(message, from: peer, exporter: exporter) }
            }
        }
        pending[ObjectIdentifier(peer)] = Pending(peer: peer)
        peer.start()
        // A connection that doesn't finish the handshake and auth in time is dropped.
        Task { [weak self, weak peer] in
            try? await Task.sleep(for: .seconds(LinkState.connectTimeout))
            guard let self, let peer, self.pending[ObjectIdentifier(peer)] != nil else { return }
            peer.close()
        }
    }

    private func peerChanged(_ peer: PeerConnection, _ state: PeerConnection.State, exporter: Data?) {
        let id = ObjectIdentifier(peer)
        if connection === peer {
            if state == .closed { connectionClosed() }
            return
        }
        if pairingPeer === peer {
            if state == .closed {
                if pairingSession != nil {
                    endPairing(sending: nil, alert: "\(DeviceNaming.display(pairingSession?.peerName, fallback: "Your Mac")) closed the connection, so pairing stopped.")
                } else {
                    pairingPeer = nil
                }
            }
            return
        }
        switch state {
        case .ready:
            pending[id]?.gate.tlsReady()
            pending[id]?.exporter = exporter
        case .closed:
            pending.removeValue(forKey: id)
        case .connecting:
            break
        }
    }

    private func handle(_ message: ControlMessage, from peer: PeerConnection, exporter: Data?) {
        if connection === peer {
            guard currentGate.receive(message, exporter: nil, pairingOpen: false, known: []) == .accept else {
                peer.close()
                return
            }
            handle(message)
            return
        }
        if pairingPeer === peer {
            pairingReceived(message)
            return
        }
        let id = ObjectIdentifier(peer)
        guard var p = pending[id] else { return }
        if let exporter {
            // Data only arrives once the TLS handshake is done.
            p.gate.tlsReady()
            p.exporter = exporter
        }
        let verdict = p.gate.receive(message, exporter: p.exporter, pairingOpen: pairing.isOpen, known: pairedMacs)
        pending[id] = p
        switch verdict {
        case .accept, .close:
            peer.close()
        case .known(let mac):
            store.save(mac) // keeps its latest name
            pairedMacs = store.peers()
            // A Mac that's reconnecting replaces its own old link; another Mac has to wait its turn.
            if let connectedMac, connectedMac.id != mac.id, connection != nil {
                peer.close()
                return
            }
            promote(p, mac: mac)
            // Its first login confirms a new pairing: stop offering the public pairing key.
            if pairing.macAuthenticated(mac.id, wanted: pairingWanted) {
                restartListener()
                scheduleTick()
            }
        case .startPairing:
            startPairing(p, start: message)
        }
    }

    private func promote(_ p: Pending, mac: PairedPeer) {
        pending[ObjectIdentifier(p.peer)] = nil
        if let old = connection {
            connection = nil
            old.close()
            connectionClosed()
        }
        connection = p.peer
        currentGate = p.gate
        connectedMac = mac
        let peer = p.peer
        netQueue.async { peer.isAuthenticated = true }
        isConnected = true
        UIApplication.shared.isIdleTimerDisabled = true
        send(.hello(Hello(deviceName: deviceName, posture: posture, panes: panes)))
    }

    private func connectionClosed() {
        isConnected = false
        connection = nil
        connectedMac = nil
        currentGate = ReceiverGate()
        titles = [:]
        windowList = []
        appIcons = [:]
        apps = []
        UIApplication.shared.isIdleTimerDisabled = false
        clearRenderers()
    }

    private func handle(_ message: ControlMessage) {
        switch message {
        case .streamStarted(let paneID, let title):
            titles[paneID] = title
        case .streamStopped(let paneID):
            titles[paneID] = nil
            if renderers.indices.contains(paneID) {
                let renderer = renderers[paneID]
                netQueue.async { renderer.clear() }
            }
        case .windowList(let list):
            windowList = WindowSwitcher.sanitize(list)
        case .appIcon(let appID, let png):
            guard png.count <= WindowSwitcher.maxIconBytes,
                  appIcons[appID] != nil || appIcons.count < WindowSwitcher.maxIcons,
                  let image = UIImage(data: png),
                  max(image.size.width * image.scale, image.size.height * image.scale) <= CGFloat(WindowSwitcher.iconPixels * 2)
            else { return }
            appIcons[appID] = image
        case .appCatalog(let list):
            apps = WindowSwitcher.sanitize(list)
        case .hello, .layout, .input, .requestKeyframe, .auth, .pairStart, .pairKey, .pairReveal, .pairConfirm, .pairReject,
             .requestWindowList, .showWindow, .requestApps, .launchApp, .closeWindow, .quitApp:
            break
        }
    }

    // MARK: - Layout and input

    /// Folding, unfolding and rotating pass through several sizes in a row; the layout goes to the
    /// Mac once the size has stayed put this long, so it resizes and restarts each window once.
    private static let layoutSettle: Duration = .milliseconds(350)
    private var layoutTask: Task<Void, Never>?

    /// `maxFPS` is the refresh rate of the screen the view is on now.
    func updateLayout(_ layout: PaneLayout, scale: Double, fill: Bool, maxFPS: Int) {
        layoutTask?.cancel()
        // The first layout goes right away; later ones wait for the size to settle.
        guard !panes.isEmpty else { applyLayout(layout, scale: scale, fill: fill, maxFPS: maxFPS); return }
        layoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.layoutSettle)
            guard !Task.isCancelled else { return }
            self?.applyLayout(layout, scale: scale, fill: fill, maxFPS: maxFPS)
        }
    }

    /// Folded in Laptop: keep streaming at the laptop window's size (the phone shows it sideways), so
    /// the Mac resizes nothing on the way in or out. Only with no laptop layout yet is `fallback` sent.
    func keepForSideways(fallback: PaneLayout, scale: Double, fill: Bool, maxFPS: Int) {
        layoutTask?.cancel()
        guard posture != .laptop || panes.isEmpty else { return }
        updateLayout(fallback, scale: scale, fill: fill, maxFPS: maxFPS)
    }

    private func applyLayout(_ layout: PaneLayout, scale: Double, fill: Bool, maxFPS: Int) {
        let newPanes = layout.paneInfos(scale: scale, maxFPS: maxFPS, fill: fill)
        guard newPanes != panes || layout.posture != posture else { return }
        posture = layout.posture
        panes = newPanes
        if focusedPane >= newPanes.count { focusedPane = 0 }
        // The Mac restarts every stream at the new sizes.
        titles = [:]
        clearRenderers()
        send(.layout(posture: posture, panes: panes))
    }

    func send(_ input: InputKind, pane: Int) {
        focusedPane = pane
        send(.input(InputEvent(paneID: pane, kind: input)))
    }

    /// The panes the phone is showing now.
    var paneIDs: [Int] { panes.map(\.id) }

    /// Asks the Mac for a fresh window list (the app bar came on screen).
    func requestWindowList() {
        send(.requestWindowList)
    }

    /// Closes a Mac window (its close button).
    func closeWindow(_ windowID: UInt32) {
        guard windowList.contains(where: { $0.id == windowID }) else { return }
        send(.closeWindow(windowID: windowID))
    }

    /// Quits a Mac app that has a window in the list.
    func quitApp(_ appID: String) {
        guard windowList.contains(where: { $0.appID == appID }) else { return }
        send(.quitApp(appID: appID))
    }

    /// Asks the Mac for the apps it can open.
    func requestApps() {
        send(.requestApps)
    }

    /// Opens an app on the Mac and shows its window on this pane.
    func launchApp(_ appID: String, on paneID: Int) {
        guard apps.contains(where: { $0.appID == appID }) else { return }
        focusedPane = paneID
        send(.launchApp(paneID: paneID, appID: appID))
    }

    /// Shows a Mac window on a pane, and brings it to the front on the Mac so typing goes to it.
    func showWindow(_ windowID: UInt32, on paneID: Int) {
        guard windowList.contains(where: { $0.id == windowID }) else { return }
        // Light the button now; the Mac's next list confirms it.
        windowList = WindowSwitcher.showing(windowID, on: paneID, in: windowList)
        focusedPane = paneID
        send(.showWindow(paneID: paneID, windowID: windowID))
    }

    func sendKey(_ input: InputKind) {
        send(.input(InputEvent(paneID: focusedPane, kind: input)))
    }

    private func send(_ message: ControlMessage) {
        guard isConnected, let connection else { return }
        netQueue.async { connection.send(.control(message)) }
    }

    private func clearRenderers() {
        let renderers = self.renderers
        netQueue.async { renderers.forEach { $0.clear() } }
    }
}
