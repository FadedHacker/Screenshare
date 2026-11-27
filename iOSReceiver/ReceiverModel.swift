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

    private let netQueue = DispatchQueue(label: "net", qos: .userInteractive)
    private var listener: NWListener?
    private var connection: PeerConnection?
    private var posture: Posture = .single
    private var panes: [PaneInfo] = []
    private var listenerBackoff = Backoff(initial: 0.5, maximum: 30)
    private var restartTask: Task<Void, Never>?

    private static let nameKey = "deviceName"
    private static let suffixKey = "deviceNameSuffix"

    init() {
        deviceName = Self.loadName()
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
        restartTask?.cancel()
        restartTask = nil
        guard listener == nil else { return }
        do {
            let listener = try NWListener(using: PeerConnection.parameters())
            listener.service = NWListener.Service(name: deviceName, type: bonjourServiceType)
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
        restartTask?.cancel()
        restartTask = nil
        listener?.cancel()
        listener = nil
        connection?.close()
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

    private func accept(_ nw: NWConnection) {
        connection?.close()
        let peer = PeerConnection(connection: nw, queue: netQueue)
        let renderers = self.renderers
        peer.onState = { [weak self, weak peer] state in
            Task { @MainActor in
                guard let self, let peer, self.connection === peer else { return }
                self.connectionChanged(state)
            }
        }
        peer.onPacket = { [weak self] packet in
            switch packet {
            case .videoFormat(let format):
                if renderers.indices.contains(format.paneID) { renderers[format.paneID].setFormat(format) }
            case .videoFrame(let frame):
                if renderers.indices.contains(frame.paneID) { renderers[frame.paneID].enqueue(frame) }
            case .control(let message):
                Task { @MainActor in self?.handle(message) }
            }
        }
        connection = peer
        peer.start()
    }

    private func connectionChanged(_ state: PeerConnection.State) {
        switch state {
        case .ready:
            isConnected = true
            UIApplication.shared.isIdleTimerDisabled = true
            send(.hello(Hello(deviceName: deviceName, posture: posture, panes: panes)))
        case .closed:
            isConnected = false
            connection = nil
            titles = [:]
            UIApplication.shared.isIdleTimerDisabled = false
            clearRenderers()
        case .connecting:
            break
        }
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
        case .hello, .layout, .input, .requestKeyframe:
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
