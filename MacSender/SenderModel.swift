import AppKit
import Network
import ScreenCaptureKit
import ScreenshareKit

struct Phone: Identifiable, Hashable {
    let name: String
    let endpoint: NWEndpoint
    /// What the phone advertises (its ID, version, and whether it's open to pairing).
    /// Nil for a phone on protocol 3 or older.
    let advert: PhoneAdvert?
    /// The `id` in its TXT record exactly as advertised (nil if there's none), so rows with a
    /// malformed one can be dropped rather than shown as an old-version phone.
    let advertisedID: String?
    var id: String { name }
    var phoneID: String? { advert?.phoneID }
}


@MainActor
final class SenderModel: ObservableObject {
    /// Every phone in the browse results with a valid (or no) advertised ID, by name. The menu
    /// shows `phoneListing`, not this.
    @Published private(set) var phones: [Phone] = []
    /// When each name in `phones` first showed up (newest unpaired phones are listed first).
    private var phoneFirstSeen: [String: Date] = [:]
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
    /// Phones this Mac has paired with (names and keys from the Keychain).
    @Published private(set) var pairedPhones: [PairedPeer] = []
    /// The pairing in progress, if any: which phone, and the code to compare once it's known.
    @Published private(set) var pairingState: PairingUI?

    struct PairingUI: Equatable {
        /// The phone's Bonjour name.
        let phone: String
        /// The phone's ID from its advert: failures are counted by this, never by the name.
        let phoneID: String
        var sas: String?
        var confirmedHere = false
    }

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
    private let store = KeychainPairingStore(service: "com.gagemcgilvra.screenshare.pairing")
    private let macID: String
    private var browser: NWBrowser?
    private var connection: PeerConnection?
    /// What the current connection is allowed to do (nothing until TLS, and on a pairing
    /// connection nothing until the phone hands over its key).
    private var gate: SenderGate?
    /// The phone ID of the current connection.
    @Published private(set) var currentPhoneID: String?
    /// Failed pairings with each phone and which pairings aren't confirmed yet, by phone ID.
    /// Kept in UserDefaults so a relaunch doesn't reset a lockout.
    @Published private(set) var ledger = LockoutPersistence.loadLedger() {
        didSet { if ledger != oldValue { LockoutPersistence.save(ledger) } }
    }
    private var active: [Int: ActiveStream] = [:]
    private var reconnectTask: Task<Void, Never>?
    /// The pairing connection (never used for anything but pairing) and its state machine.
    private var pairingConnection: PeerConnection?
    private var pairingSession: PairingSession?
    private var pairingToken = 0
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

    init() {
        macID = store.localID()
        pairedPhones = store.peers()
    }

    private static var macName: String { Host.current().localizedName ?? "Mac" }

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: bonjourServiceType, domain: nil),
                                using: PeerConnection.browseParameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> Phone? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                var advert: PhoneAdvert?
                var advertisedID: String?
                if case .bonjour(let txt) = result.metadata {
                    let dictionary = txt.dictionary
                    advert = PhoneAdvert(txt: dictionary)
                    advertisedID = dictionary["id"]
                }
                return Phone(name: name, endpoint: result.endpoint, advert: advert, advertisedID: advertisedID)
            }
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

    // MARK: - Pairing

    func pairedPhone(_ phone: Phone) -> PairedPeer? {
        phone.phoneID.flatMap { id in pairedPhones.first { $0.id == id } }
    }

    /// Why this phone can't be used from here, if it can't.
    func incompatibility(_ phone: Phone) -> String? {
        guard let version = phone.advert?.protocolVersion, version >= protocolVersion else {
            return "Update Screenshare on this phone."
        }
        return version > protocolVersion ? "Update Screenshare on this Mac." : nil
    }

    /// How long until this phone may be paired again after failed pairings (0 s if now): the
    /// longer of its own lockout and the whole Mac's (see `MacPairingLedger`).
    func pairingWait(_ phone: Phone, now: Date = Date()) -> MacPairingLedger.Wait {
        ledger.wait(for: phone.phoneID, now: now)
    }

    /// Starts pairing with a phone that's open to it. Nothing is trusted on this connection: it
    /// only carries the key exchange, and both users compare the code it produces.
    func pair(_ phone: Phone) {
        errorMessage = nil
        guard incompatibility(phone) == nil, let advert = phone.advert else {
            errorMessage = incompatibility(phone)
            return
        }
        guard advert.pairable else {
            errorMessage = "\(phone.name) isn't open to pairing. On the phone, tap ••• › Pair a new Mac."
            return
        }
        let wait = pairingWait(phone)
        guard wait.seconds == 0 else {
            let seconds = Int(wait.seconds.rounded(.up))
            errorMessage = wait.isGlobal
                ? "Pairing on this Mac is paused for \(seconds) s because too many pairings failed. "
                  + "If that wasn't you, someone nearby may be pretending to be a phone."
                : "Pairing with \(phone.name) failed too often. Try again in \(seconds) s."
            return
        }
        guard pairingState == nil else { return }
        let connection: PeerConnection
        do {
            connection = try PeerConnection(endpoint: phone.endpoint,
                                            key: PreSharedKey(key: PairingCrypto.publicPairingKey, identity: PairingCrypto.pairingIdentity),
                                            queue: netQueue)
        } catch {
            errorMessage = "This Mac can't make a secure connection (\(error))."
            return
        }
        pairingToken += 1
        let token = pairingToken
        let phoneID = advert.phoneID
        let macID = self.macID
        pairingState = PairingUI(phone: phone.name, phoneID: phoneID)
        connection.onState = { [weak self, weak connection] state in
            guard let connection else { return }
            switch state {
            case .ready:
                // The transcript is bound to this TLS session, so a relay between two sessions shows different codes.
                let exporter = connection.exporter()
                Task { @MainActor in self?.pairingReady(token: token, exporter: exporter, macID: macID, phoneID: phoneID) }
            case .closed:
                let tlsFailure = connection.wasReady ? nil : connection.tlsFailure
                Task { @MainActor in self?.pairingClosed(token: token, tlsFailure: tlsFailure) }
            case .connecting:
                break
            }
        }
        connection.onPacket = { [weak self] packet in
            guard case .control(let message) = packet else { return }
            Task { @MainActor in self?.pairingReceived(message, token: token) }
        }
        pairingConnection = connection
        connection.start()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(PairingSession.timeout))
            guard let self, self.pairingToken == token, self.pairingState != nil else { return }
            self.endPairing(sending: .pairReject, error: "Pairing took too long, so it stopped. Try again.")
        }
    }

    /// The user checked the code on both screens and they're the same.
    func confirmPairing() {
        guard var session = pairingSession else { return }
        let out = session.confirm()
        pairingSession = session
        pairingStepped(out)
    }

    /// The codes differ (or the user gave up): stop, and tell the phone.
    func rejectPairing(mismatch: Bool) {
        guard var session = pairingSession else {
            endPairing(sending: nil, error: nil)
            return
        }
        let out = session.reject()
        pairingSession = session
        endPairing(sending: out.first, error: mismatch
                   ? "Pairing stopped because the codes didn't match. Someone nearby may be pretending to be your phone. "
                     + "Pair again only with the phone in your hand." : nil)
    }

    private func pairingReady(token: Int, exporter: Data?, macID: String, phoneID: String) {
        guard token == pairingToken, pairingState != nil else { return }
        guard let exporter else {
            endPairing(sending: nil, error: "Couldn't set up a secure connection to the phone.")
            return
        }
        let session = PairingSession(macID: macID, macName: Self.macName, phoneID: phoneID, channelBinding: exporter)
        pairingSession = session
        if let start = session.startMessage, let connection = pairingConnection {
            netQueue.async { connection.send(.control(start)) }
        }
    }

    private func pairingReceived(_ message: ControlMessage, token: Int) {
        guard token == pairingToken, var session = pairingSession else { return }
        let out = session.receive(message)
        pairingSession = session
        pairingStepped(out)
    }

    /// After every step: send what the session says, and show where it is.
    private func pairingStepped(_ out: [ControlMessage]) {
        guard let session = pairingSession, let ui = pairingState else { return }
        switch session.phase {
        case .awaitingKey, .awaitingStart, .awaitingReveal:
            send(out)
        case .comparing(let sas, let confirmedHere):
            send(out)
            pairingState = PairingUI(phone: ui.phone, phoneID: ui.phoneID, sas: sas, confirmedHere: confirmedHere)
        case .paired(let phone):
            // Both users confirmed and both tags checked out: only now is anything stored. It's
            // provisional until the first connect with the new key (see MacPairingLedger).
            store.save(phone)
            pairedPhones = store.peers()
            endPairing(sending: out.first, error: nil, outcome: .paired)
            // Connect for real with the new long-term key once the phone is listening with it.
            reconnect = Reconnect(phone: ui.phone, assignments: [:])
            scheduleReconnect()
        case .failed(let failure):
            endPairing(sending: out.first, error: Self.describe(failure, phone: ui.phone))
        }
    }

    private func send(_ messages: [ControlMessage]) {
        guard let connection = pairingConnection, !messages.isEmpty else { return }
        netQueue.async { for m in messages { connection.send(.control(m)) } }
    }

    private static func describe(_ failure: PairingSession.Failure, phone: String) -> String {
        switch failure {
        case .rejectedByPeer:
            return "Pairing stopped on \(phone). If the phone said the codes didn't match, someone nearby may be "
                + "pretending to be one of your devices."
        case .rejectedHere:
            return "Pairing stopped."
        case .badConfirmation, .badCommitment, .badKey, .wrongPeer, .unexpectedMessage:
            return "Pairing stopped: \(phone) answered in a way a real phone wouldn't. Someone nearby may be "
                + "pretending to be your phone."
        }
    }

    private func pairingClosed(token: Int, tlsFailure: OSStatus?) {
        guard token == pairingToken, let ui = pairingState else { return }
        if pairingSession == nil, tlsFailure != nil {
            endPairing(sending: nil, error: "\(ui.phone) isn't open to pairing any more. On the phone, tap ••• › Pair a new Mac.")
        } else {
            endPairing(sending: nil, error: "\(ui.phone) closed the connection, so pairing stopped.")
        }
    }

    /// Ends the pairing attempt: send a last message if there is one, close, and count a failure
    /// if it got as far as the phone (the commit was sent).
    private func endPairing(sending last: ControlMessage?, error: String?, outcome: MacPairingLedger.Outcome? = nil) {
        let outcome = outcome ?? (pairingSession == nil ? .unreached : .failed)
        if let ui = pairingState { ledger.attemptEnded(phoneID: ui.phoneID, outcome) }
        let failed = outcome != .paired
        if let connection = pairingConnection {
            netQueue.async {
                if let last { connection.sendAndClose(.control(last)) } else { connection.close() }
            }
        }
        pairingConnection = nil
        pairingSession = nil
        pairingState = nil
        pairingToken += 1
        if let error {
            errorMessage = error
            if failed { NSSound.beep() }
        }
    }

    /// Removes the phone's key here. It has to pair again with a new code.
    func forget(phoneID: String) {
        let reconnectID = reconnect.flatMap { r in phones.first { $0.name == r.phone }?.phoneID }
        if currentPhoneID == phoneID || reconnectID == phoneID { disconnect() }
        store.remove(id: phoneID)
        pairedPhones = store.peers()
        ledger.forget(phoneID: phoneID)
    }

    // MARK: - Connection

    func connect(_ phone: Phone) {
        // Connecting by hand to the phone that dropped off still puts its windows back.
        if reconnect?.phone != phone.name { reconnect = nil }
        reconnectTask?.cancel()
        errorMessage = nil
        if let problem = incompatibility(phone) {
            errorMessage = problem
            return
        }
        guard pairingState == nil else { return }
        guard pairedPhone(phone) != nil else {
            errorMessage = "Pair with \(phone.name) first."
            return
        }
        open(phone)
    }

    /// Stops a connect that hasn't finished.
    func cancelConnect() {
        disconnect()
    }

    /// The user is done: close the link and forget about reconnecting.
    func disconnect() {
        if pairingState != nil { rejectPairing(mismatch: false) }
        reconnect = nil
        reconnectTask?.cancel()
        closeCurrent(notify: true)
    }

    /// Connects to a paired phone with its long-term key.
    private func open(_ phone: Phone) {
        guard let paired = pairedPhone(phone) else { return }
        let key = PreSharedKey(key: paired.key, identity: macID)
        closeCurrent(notify: true)
        let connection: PeerConnection
        do {
            connection = try PeerConnection(endpoint: phone.endpoint, key: key, queue: netQueue)
        } catch {
            errorMessage = "This Mac can't make a secure connection (\(error))."
            return
        }
        let phoneID = paired.id
        let token = link.begin(peer: phone.name)
        gate = SenderGate(phoneID: phoneID)
        currentPhoneID = phoneID
        let auth = (macID: macID, macName: Self.macName)
        // Every callback carries its connection's token, so a late close or packet from an
        // older connection can't touch this one.
        connection.onState = { [weak self, weak connection] state in
            guard let connection else { return }
            if state == .ready {
                // First message: prove which key this Mac holds, bound to this connection.
                guard let exporter = connection.exporter() else { connection.close(); return }
                let proof = PairingCrypto.proof(key: key.key, exporter: exporter, macID: auth.macID)
                connection.send(.control(.auth(Auth(macID: auth.macID, macName: auth.macName, proof: proof))))
            }
            let failure = connection.failure
            let tlsFailure = connection.wasReady ? nil : connection.tlsFailure
            Task { @MainActor in self?.connectionChanged(state, token: token, failure: failure, tlsFailure: tlsFailure) }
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
        gate = nil
        currentPhoneID = nil
        link.reset()
        panes = []
    }

    private func connectionChanged(_ state: PeerConnection.State, token: Int, failure: String?, tlsFailure: OSStatus?) {
        guard link.isCurrent(token), let peer = link.peer else { return }
        if state == .ready { gate?.tlsReady() }
        guard state == .closed else { return }
        if let tlsFailure, gate != nil {
            // The keys didn't match, so retrying won't help.
            reconnect = nil
            if let id = currentPhoneID, ledger.handshakeRefused(phoneID: id) == .dropKey {
                // A pairing that only this side saved (the phone missed the last Match): drop it.
                store.remove(id: id)
                pairedPhones = store.peers()
                errorMessage = "Pairing didn't finish on \(peer). Pair again."
            } else {
                errorMessage = "\(peer) didn't accept this Mac (TLS \(tlsFailure)). If you forgot this Mac on the phone, "
                    + "forget the phone here and pair again."
            }
        } else if link.deviceName != nil {
            // It was working: remember the windows and reconnect when the phone comes back.
            reconnect = Reconnect(phone: peer, assignments: assignments)
        } else if reconnect == nil {
            errorMessage = "Couldn't connect to \(peer)." + (failure.map { " \($0)" } ?? "")
        }
        for id in Array(active.keys) { stopStream(pane: id, notify: false) }
        assignments = [:]
        connection = nil
        gate = nil
        currentPhoneID = nil
        link.closed(token)
        panes = []
        scheduleReconnect()
    }

    private func checkTimeout(_ token: Int) {
        let peer = link.peer ?? "The phone"
        guard link.timedOut(token) else { return }
        connection?.close()
        connection = nil
        gate = nil
        currentPhoneID = nil
        if reconnect == nil {
            errorMessage = "\(peer) didn't answer. Check that Screenshare is open on the phone, then try again."
        }
        scheduleReconnect()
    }

    /// What the menu shows: paired phones first, then a few others (see `NearbyList`), so fake
    /// adverts can't push the real phone or the rest of the menu off-screen.
    var phoneListing: (phones: [Phone], hidden: Int) {
        let candidates = phones.map {
            NearbyList.Candidate(name: $0.name, advertisedID: $0.advertisedID,
                                 firstSeen: phoneFirstSeen[$0.name] ?? .distantPast)
        }
        let paired = Dictionary(pairedPhones.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let pinned = Set([pairingState?.phone, connectingName, reconnect?.phone].compactMap { $0 })
        let listing = NearbyList.build(candidates, paired: paired, pinned: pinned)
        return (listing.visible.map { phones[$0] }, listing.hiddenCount)
    }

    private func phonesChanged(_ results: [Phone]) {
        // Malformed IDs are fakes: drop them. One entry per name.
        var seen = Set<String>()
        let found = results.filter { phone in
            guard phone.advertisedID.map(PairingCrypto.isValidID) ?? true else { return false }
            return seen.insert(phone.name).inserted
        }.sorted { $0.name < $1.name }
        let appeared = Set(found.map(\.name)).subtracting(phones.map(\.name))
        let now = Date()
        phoneFirstSeen = phoneFirstSeen.filter { seen.contains($0.key) }
        for name in appeared where phoneFirstSeen[name] == nil { phoneFirstSeen[name] = now }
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
        guard link.isCurrent(token), case .control(let message) = packet, var gate = self.gate else { return }
        // Packets only arrive after the TLS handshake, even if this overtook the `.ready` hop.
        gate.tlsReady()
        // Nothing from an unauthenticated connection is acted on: no input, no streams.
        let verdict = gate.receive(message)
        self.gate = gate
        switch verdict {
        case .accept:
            break
        case .close:
            errorMessage = "\(link.peer ?? "The phone") sent something unexpected, so this Mac disconnected."
            disconnect()
            return
        }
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
            // The phone logged in with the key: a just-made pairing is confirmed on both sides.
            if let id = currentPhoneID { _ = ledger.authenticated(phoneID: id) }
            // Keep the name the phone goes by now (it can be renamed).
            if let id = currentPhoneID, var phone = store.peer(id: id), let name = DeviceNaming.clean(hello.deviceName),
               phone.name != name {
                phone.name = name
                store.save(phone)
                pairedPhones = store.peers()
            }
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
        case .streamStarted, .streamStopped, .auth, .pairStart, .pairKey, .pairReveal, .pairConfirm, .pairReject:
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
