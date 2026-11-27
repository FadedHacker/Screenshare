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
    /// Whether the phone shows a pairing code, and which one.
    @Published private(set) var pairing = PairingWindow()
    /// The user asked to pair another Mac (with none paired, pairing is always open).
    @Published private(set) var pairRequested = false
    /// The Mac on the current connection.
    @Published private(set) var connectedMac: PairedPeer?

    private let netQueue = DispatchQueue(label: "net", qos: .userInteractive)
    private let store = KeychainPairingStore(service: "com.gagemcgilvra.screenshare.pairing")
    private let phoneID: String
    private var listener: NWListener?
    /// The authenticated connection. Others wait in `pending` until their `auth` checks out.
    private var connection: PeerConnection?
    private var pending: [ObjectIdentifier: Pending] = [:]
    private var currentGate = ReceiverGate()
    private var pairingTask: Task<Void, Never>?
    /// Between `start()` and `stop()` (the app is in the foreground).
    private var running = false
    private var posture: Posture = .single
    private var panes: [PaneInfo] = []
    private var listenerBackoff = Backoff(initial: 0.5, maximum: 30)
    private var restartTask: Task<Void, Never>?

    private static let nameKey = "deviceName"
    private static let suffixKey = "deviceNameSuffix"
    /// At most this many connections may be in the handshake at once.
    private static let maxPending = 4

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

    /// Renames the phone and advertises it under the new name.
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
            // Each paired Mac's key, plus the one-time pairing key while a code is showing.
            var keys = pairedMacs.map { PreSharedKey(key: $0.key, identity: $0.id) }
            if let key = pairingKey { keys.append(PreSharedKey(key: key, identity: PairingCrypto.pairingIdentity)) }
            let listener = try NWListener(using: PeerConnection.parameters(keys: keys))
            let advert = PhoneAdvert(phoneID: phoneID, pairingSalt: pairing.offer?.salt)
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

    private var pairingKey: Data? {
        pairing.offer.map { PairingCrypto.pairingKey(code: $0.code, salt: $0.salt, phoneID: phoneID) }
    }

    /// Shows a code so another Mac can pair.
    func pairNewMac() {
        pairRequested = true
        if pairing.open() { restartListener() } else { scheduleTick() }
    }

    func cancelPairing() {
        pairRequested = false
        if !pairingWanted, pairing.close() { restartListener() }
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
            let tlsFailure = peer.tlsFailure
            let wasReady = peer.wasReady
            Task { @MainActor in self?.peerChanged(peer, state, exporter: exporter, tlsFailure: tlsFailure, wasReady: wasReady) }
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

    private func peerChanged(_ peer: PeerConnection, _ state: PeerConnection.State, exporter: Data?,
                             tlsFailure: OSStatus?, wasReady: Bool) {
        let id = ObjectIdentifier(peer)
        if connection === peer {
            if state == .closed { connectionClosed() }
            return
        }
        switch state {
        case .ready:
            pending[id]?.gate.tlsReady()
            pending[id]?.exporter = exporter
        case .closed:
            guard pending.removeValue(forKey: id) != nil else { return }
            // A handshake that failed while a code is showing is a wrong code, unless the Mac just
            // offered a key this phone doesn't have (it was forgotten here).
            if !wasReady, let tlsFailure, tlsFailure != PeerConnection.unknownIdentityStatus,
               pairing.offer != nil, pairing.wrongCode() {
                restartListener()
            }
        case .connecting:
            break
        }
    }

    private func handle(_ message: ControlMessage, from peer: PeerConnection, exporter: Data?) {
        if connection === peer {
            guard currentGate.receive(message, exporter: nil, pairingKey: nil, known: []) == .accept else {
                peer.close()
                return
            }
            handle(message)
            return
        }
        let id = ObjectIdentifier(peer)
        guard var p = pending[id] else { return }
        if let exporter {
            // Data only arrives once the TLS handshake is done.
            p.gate.tlsReady()
            p.exporter = exporter
        }
        let verdict = p.gate.receive(message, exporter: p.exporter, pairingKey: pairingKey, known: pairedMacs)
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
        case .newPairing(let macID, let macName):
            let mac = PairedPeer(id: macID, name: macName, key: PairingCrypto.newKey())
            store.save(mac)
            pairedMacs = store.peers()
            pairing.paired()
            pairRequested = false
            let reply = ControlMessage.paired(phoneID: phoneID, phoneName: deviceName, key: mac.key)
            netQueue.async { peer.send(.control(reply)) }
            promote(p, mac: mac)
            // The code is used up: listen again without it, and with the new Mac's key.
            restartListener()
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
        case .hello, .layout, .input, .requestKeyframe, .auth, .paired:
            break
        }
    }

    // MARK: - Layout and input

    func updateLayout(_ layout: PaneLayout, scale: Double, fill: Bool) {
        let fps = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.maximumFramesPerSecond }
            .max() ?? 60
        let newPanes = layout.paneInfos(scale: scale, maxFPS: fps, fill: fill)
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
