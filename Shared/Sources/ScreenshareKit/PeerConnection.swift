#if canImport(Network)
import Foundation
import Network

/// One TCP link between sender and receiver, carrying framed `Packet`s.
/// All callbacks run on `queue`.
public final class PeerConnection: @unchecked Sendable {
    public enum State: Equatable {
        case connecting, ready, closed
    }

    public let queue: DispatchQueue
    public var onPacket: ((Packet) -> Void)?
    public var onState: ((State) -> Void)?

    private let connection: NWConnection
    private var reader = PacketReader()
    private var bytesInFlight = 0
    private var closed = false
    /// Bumped on every viability change, so a stale "not viable" timer does nothing.
    private var viabilityGeneration = 0

    /// Why the link failed or is stuck, if the system said; read on `queue` (e.g. in `onState`).
    public private(set) var failure: String?

    /// How long a link may stay not viable (Wi-Fi gone, peer out of range) before it's dropped.
    public static let viabilityGrace: TimeInterval = 4

    /// Above this many unsent bytes the link is backed up, and the sender should skip frames.
    public static let congestionLimit = 3 << 20

    public static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        // Idle windows send nothing, so keepalives are what notice a phone that went away:
        // the first probe after 5 s idle, then every 2 s, dropped after 3 misses (about 11 s).
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = Int(LinkState.connectTimeout)
        // Drop the link if sent data goes unacknowledged this long.
        tcp.connectionDropTime = 10
        let params = NWParameters(tls: nil, tcp: tcp)
        // Lets the Mac and phone talk directly over AWDL when they aren't on the same Wi-Fi.
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVideo
        return params
    }

    public convenience init(endpoint: NWEndpoint, queue: DispatchQueue) {
        self.init(connection: NWConnection(to: endpoint, using: Self.parameters()), queue: queue)
    }

    public init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onState?(.ready)
                self.receive()
            case .failed(let error):
                self.failure = error.localizedDescription
                self.finish()
            case .cancelled:
                self.finish()
            case .waiting(let error):
                // Usually a peer that went away; don't sit retrying forever. The caller's connect
                // timeout ends every other kind of wait.
                self.failure = error.localizedDescription
                if Self.isFatalWait(error) { self.connection.cancel() }
            default:
                break
            }
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            guard let self else { return }
            self.viabilityGeneration += 1
            guard !viable else { return }
            let generation = self.viabilityGeneration
            self.queue.asyncAfter(deadline: .now() + Self.viabilityGrace) { [weak self] in
                guard let self, self.viabilityGeneration == generation, !self.closed else { return }
                self.failure = "The connection was lost."
                self.connection.cancel()
            }
        }
        onState?(.connecting)
        connection.start(queue: queue)
    }

    /// Waits that won't fix themselves: the peer refused, or this app isn't allowed on the local network.
    static func isFatalWait(_ error: NWError) -> Bool {
        switch error {
        case .posix(let code): return code == .ECONNREFUSED
        case .dns(let code): return code == -65570 // kDNSServiceErr_PolicyDenied: local network access denied
        default: return false
        }
    }

    public func close() {
        connection.cancel()
    }

    /// Call on `queue`.
    public var isCongested: Bool { bytesInFlight > Self.congestionLimit }

    public func send(_ packet: Packet) {
        guard !closed, let data = try? PacketCoder.encode(packet) else { return }
        bytesInFlight += data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.bytesInFlight -= data.count
            if error != nil { self.close() }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    for packet in try self.reader.append(data) { self.onPacket?(packet) }
                } catch {
                    self.close()
                    return
                }
            }
            if isComplete || error != nil {
                self.close()
            } else {
                self.receive()
            }
        }
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        onState?(.closed)
    }
}
#endif
