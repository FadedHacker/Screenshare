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

    /// Above this many unsent bytes the link is backed up, and the sender should skip frames.
    public static let congestionLimit = 3 << 20

    public static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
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
            case .failed, .cancelled:
                self.finish()
            case .waiting(let error):
                // Usually a peer that went away; don't sit retrying forever.
                if case .posix(let code) = error, code == .ECONNREFUSED { self.finish() }
            default:
                break
            }
        }
        onState?(.connecting)
        connection.start(queue: queue)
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
