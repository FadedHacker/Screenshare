#if canImport(Network)
import Foundation
import Network
import Security

/// A TLS pre-shared key and the identity it goes by in the handshake.
public struct PreSharedKey: Equatable, Sendable {
    public var key: Data
    public var identity: String

    public init(key: Data, identity: String) {
        self.key = key
        self.identity = identity
    }
}

/// One TLS-over-TCP link between sender and receiver, carrying framed `Packet`s.
/// All callbacks run on `queue`.
public final class PeerConnection: @unchecked Sendable {
    public enum State: Equatable {
        case connecting, ready, closed
    }

    public let queue: DispatchQueue
    public var onPacket: ((Packet) -> Void)?
    public var onState: ((State) -> Void)?

    private let connection: NWConnection
    /// Until `isAuthenticated`, only small packets are accepted (`maxUnauthenticatedPacketSize`).
    private var reader = PacketReader(limit: maxUnauthenticatedPacketSize)
    private var bytesInFlight = 0
    private var closed = false
    /// Bumped on every viability change, so a stale "not viable" timer does nothing.
    private var viabilityGeneration = 0

    /// Why the link failed or is stuck, if the system said; read on `queue` (e.g. in `onState`).
    public private(set) var failure: String?
    /// The TLS error, if the handshake (or a record) failed. With a pre-shared key this usually
    /// means the two sides had different keys (a forgotten pairing), or the phone closed pairing.
    public private(set) var tlsFailure: OSStatus?
    /// True once the TLS handshake finished. Read on `queue`.
    public private(set) var wasReady = false
    /// Set by the owner (on `queue`) once the peer has authenticated, so video can be let through
    /// without hopping to the main thread.
    public var isAuthenticated = false

    /// How long a link may stay not viable (Wi-Fi gone, peer out of range) before it's dropped.
    public static let viabilityGrace: TimeInterval = 4

    /// Above this many unsent bytes the link is backed up, and the sender should skip frames.
    public static let congestionLimit = 3 << 20

    /// errSSLUnknownPSKIdentity: the client offered a key the server doesn't have (e.g. the phone forgot this Mac).
    public static let unknownIdentityStatus: OSStatus = -9864

    /// The only cipher suites a connection may use: ECDHE-PSK, so every connection has an ephemeral
    /// key exchange and a recorded handshake can't be attacked offline. (Plain `PSK_*` suites are never allowed.)
    public static let allowedCipherSuites: [UInt16] = [UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)]

    public enum SetupError: Error, Equatable {
        /// The cipher-suite pin couldn't be set, so no connection is made.
        case cipherSuiteUnavailable(UInt16)
    }

    public static func isAllowedCipherSuite(_ suite: UInt16) -> Bool { allowedCipherSuites.contains(suite) }

    /// TLS with pre-shared keys, for the phone's listener (all keys it accepts) and the Mac's
    /// connection (the one key it's using).
    ///
    /// Network.framework only negotiates an external PSK over TLS 1.2 PSK cipher suites (a TLS 1.3
    /// PSK-only handshake fails), so this pins TLS 1.2 and `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`
    /// (RFC 5489 / RFC 7905). The pin fails closed: if a suite can't be set this throws, and a
    /// handshake that still lands on any other suite is closed before it's reported ready.
    public static func parameters(keys: [PreSharedKey], suites: [UInt16] = allowedCipherSuites) throws -> NWParameters {
        guard !suites.isEmpty else { throw SetupError.cipherSuiteUnavailable(0) }
        var pinned: [tls_ciphersuite_t] = []
        for raw in suites {
            guard isAllowedCipherSuite(raw), let suite = tls_ciphersuite_t(rawValue: raw) else {
                throw SetupError.cipherSuiteUnavailable(raw)
            }
            pinned.append(suite)
        }
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        for psk in keys {
            sec_protocol_options_add_pre_shared_key(sec, dispatchData(psk.key), dispatchData(Data(psk.identity.utf8)))
        }
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        for suite in pinned { sec_protocol_options_append_tls_ciphersuite(sec, suite) }
        sec_protocol_options_set_tls_tickets_enabled(sec, false)
        return parameters(tls: tls)
    }

    /// For browsing only: no connection is made with these.
    public static func browseParameters() -> NWParameters { parameters(tls: nil) }

    private static func dispatchData(_ data: Data) -> __DispatchData {
        data.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
    }

    private static func parameters(tls: NWProtocolTLS.Options?) -> NWParameters {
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
        let params = NWParameters(tls: tls, tcp: tcp)
        // Lets the Mac and phone talk directly over AWDL when they aren't on the same Wi-Fi.
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVideo
        return params
    }

    public convenience init(endpoint: NWEndpoint, key: PreSharedKey, queue: DispatchQueue) throws {
        self.init(connection: NWConnection(to: endpoint, using: try Self.parameters(keys: [key])), queue: queue)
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
                // Fail closed: refuse a handshake that didn't land on a pinned ECDHE-PSK suite.
                guard let suite = self.negotiatedCipherSuite(), Self.isAllowedCipherSuite(suite) else {
                    self.failure = "The connection wasn't secure enough, so it was closed."
                    self.connection.cancel()
                    self.finish()
                    return
                }
                self.wasReady = true
                self.onState?(.ready)
                self.receive()
            case .failed(let error):
                self.failure = error.localizedDescription
                if case .tls(let status) = error { self.tlsFailure = status }
                // Cancel so the other side hears about it now rather than at its own timeout.
                self.connection.cancel()
                self.finish()
            case .cancelled:
                self.finish()
            case .waiting(let error):
                // Usually a peer that went away; don't sit retrying forever. The caller's connect
                // timeout ends every other kind of wait.
                self.failure = error.localizedDescription
                if case .tls(let status) = error { self.tlsFailure = status }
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

    /// Waits that won't fix themselves: the peer refused, this app isn't allowed on the local
    /// network, or the TLS handshake failed (the keys didn't match; retrying won't change that).
    static func isFatalWait(_ error: NWError) -> Bool {
        switch error {
        case .posix(let code): return code == .ECONNREFUSED
        case .dns(let code): return code == -65570 // kDNSServiceErr_PolicyDenied: local network access denied
        case .tls: return true
        default: return false
        }
    }

    /// This connection's TLS exporter value (RFC 5705) for `PairingCrypto.exporterLabel`. Both ends
    /// get the same bytes, and no other connection does. Call on `queue` once ready.
    public func exporter() -> Data? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        let label = PairingCrypto.exporterLabel
        let secret = label.withCString { sec_protocol_metadata_create_secret(metadata.securityProtocolMetadata, label.utf8.count, $0, 32) }
        return secret.map { Data($0 as DispatchData) }
    }

    /// The TLS cipher suite the handshake picked. Call on `queue` once ready.
    public func negotiatedCipherSuite() -> UInt16? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata.securityProtocolMetadata).rawValue
    }

    public func close() {
        connection.cancel()
    }

    /// Sends `packet`, then closes once it's handed to the network (so a last message isn't lost).
    public func sendAndClose(_ packet: Packet) {
        guard !closed, let data = try? PacketCoder.encode(packet) else { close(); return }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in self?.close() })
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
                self.reader.limit = self.isAuthenticated ? maxPacketSize : maxUnauthenticatedPacketSize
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
