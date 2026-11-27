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
    let deviceName = UIDevice.current.name

    private let netQueue = DispatchQueue(label: "net", qos: .userInteractive)
    private var listener: NWListener?
    private var connection: PeerConnection?
    private var posture: Posture = .single
    private var panes: [PaneInfo] = []

    init() {
        renderers = [PaneRenderer(id: 0), PaneRenderer(id: 1)]
        for renderer in renderers {
            let id = renderer.id
            renderer.onNeedKeyframe = { [weak self] in
                Task { @MainActor in self?.send(.requestKeyframe(paneID: id)) }
            }
        }
    }

    // MARK: - Listening

    func start() {
        guard listener == nil else { return }
        do {
            let listener = try NWListener(using: PeerConnection.parameters())
            listener.service = NWListener.Service(name: deviceName, type: bonjourServiceType)
            listener.newConnectionHandler = { [weak self] nw in
                Task { @MainActor in self?.accept(nw) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    Task { @MainActor in
                        self?.listener?.cancel()
                        self?.listener = nil
                        self?.start()
                    }
                }
            }
            listener.start(queue: netQueue)
            self.listener = listener
        } catch {
            self.listener = nil
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        connection?.close()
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
        let fps = UIScreen.main.maximumFramesPerSecond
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
