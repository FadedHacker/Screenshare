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
    /// Keyed by the advertised phone ID, never the name: two phones may advertise the same name.
    var id: String { NearbyList.key(advertisedID: advertisedID, name: name) }
    var phoneID: String? { advert?.phoneID }
}

/// One row of the menu's phone list: the phone and how it's labelled (see `NearbyList.Row`).
struct PhoneRow: Identifiable {
    let phone: Phone
    let row: NearbyList.Row
    var id: String { row.key }
}


@MainActor
final class SenderModel: ObservableObject {
    /// Every phone in the browse results with a valid (or no) advertised ID. Several may share a
    /// name or (fakes) an ID. The menu shows `phoneListing`, not this.
    @Published private(set) var phones: [Phone] = []
    /// When each phone key (`Phone.id`, the advertised ID) first showed up (newest unpaired phones
    /// are listed first).
    private var phoneFirstSeen: [String: Date] = [:]
    /// Which connection is current and how far it got (see `LinkState`).
    @Published private(set) var link = LinkState()
    @Published private(set) var posture: Posture = .single
    @Published private(set) var panes: [PaneInfo] = []
    @Published private(set) var windows: [SCWindow] = [] {
        didSet { windowListChanged() }
    }
    @Published private(set) var assignments: [Int: CGWindowID] = [:] {
        didSet { if assignments != oldValue { windowListChanged() } }
    }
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
        /// The phone's row label ("⁨Name⁩ · 3fa2", name isolated), for visible text only.
        let phone: String
        /// For VoiceOver: the isolated name alone, and the ID suffix as a separate value
        /// ("ID 3 f a 2"), so a name can't pass for the suffix.
        var accessibilityName: String = ""
        var accessibilityID: String = ""
        /// The phone's ID from its advert: failures are counted by this, never by the name.
        let phoneID: String
        var sas: String?
        var confirmedHere = false
    }

    var connectedName: String? { link.deviceName }
    /// The phone ID being connected to (`link.peer` is always a paired phone ID, never a name).
    var connectingID: String? { link.isConnecting ? link.peer : nil }

    /// The saved name of a paired phone, cleaned and isolated (`DeviceNaming.display`), for messages.
    func savedName(_ phoneID: String) -> String {
        DeviceNaming.display(pairedPhones.first { $0.id == phoneID }?.name, fallback: "The phone")
    }
    var isConnecting: Bool { link.isConnecting }

    struct Reconnect {
        /// The paired phone ID to reconnect to. Automatic reconnects only ever go to this ID.
        let phoneID: String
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
    /// The phone's window switcher: the last list sent on this connection, the apps whose icons
    /// went with it, and the loop that keeps the list fresh while connected.
    private var sentWindowList: [SharedWindow]?
    private var sentIcons: Set<String> = []
    private var windowListQueued = false
    /// Paired phones this Mac already tried connecting to on its own since they showed up. A phone
    /// leaves the set when it disappears (its app closed or went to the background), so opening
    /// Screenshare on it connects again; Disconnect also adds it, so it stays disconnected until then.
    private var autoConnectTried: Set<String> = []
    /// The apps last listed to the phone (`appCatalog`), by bundle ID. Only these can be launched from it.
    private var catalog: [String: URL] = [:]
    private var windowRefreshTask: Task<Void, Never>?
    /// How often the window list is refreshed while a phone is connected.
    private static let windowRefreshInterval: Duration = .seconds(3)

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
        let label = self.label(for: phone)
        guard incompatibility(phone) == nil, let advert = phone.advert else {
            errorMessage = incompatibility(phone)
            return
        }
        guard advert.pairable else {
            errorMessage = "\(label) isn't open to pairing. On the phone, tap ••• › Pair a new Mac."
            return
        }
        let wait = pairingWait(phone)
        guard wait.seconds == 0 else {
            let seconds = Int(wait.seconds.rounded(.up))
            errorMessage = wait.isGlobal
                ? "Pairing on this Mac is paused for \(seconds) s because too many pairings failed. "
                  + "If that wasn't you, someone nearby may be pretending to be a phone."
                : "Pairing with \(label) failed too often. Try again in \(seconds) s."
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
        let row = phoneListing.rows.first { $0.id == phone.id }?.row
        pairingState = PairingUI(phone: label,
                                 accessibilityName: row?.accessibilityName ?? DeviceNaming.display(phone.name, fallback: NearbyList.unnamed),
                                 accessibilityID: row?.idSuffix.map { "ID \(DeviceNaming.spoken($0))" } ?? "",
                                 phoneID: phoneID)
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
            var next = ui
            next.sas = sas
            next.confirmedHere = confirmedHere
            pairingState = next
        case .paired(let phone):
            // Both users confirmed and both tags checked out: only now is anything stored. It's
            // provisional until the first connect with the new key (see MacPairingLedger).
            store.save(phone)
            pairedPhones = store.peers()
            endPairing(sending: out.first, error: nil, outcome: .paired)
            // Connect for real with the new long-term key once the phone is listening with it.
            reconnect = Reconnect(phoneID: ui.phoneID, assignments: [:])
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
        if currentPhoneID == phoneID || reconnect?.phoneID == phoneID { disconnect() }
        store.remove(id: phoneID)
        pairedPhones = store.peers()
        ledger.forget(phoneID: phoneID)
    }

    // MARK: - Connection

    func connect(_ phone: Phone) {
        // Connecting by hand to the phone that dropped off still puts its windows back.
        if reconnect?.phoneID != phone.phoneID { reconnect = nil }
        reconnectTask?.cancel()
        errorMessage = nil
        if let problem = incompatibility(phone) {
            errorMessage = problem
            return
        }
        guard pairingState == nil else { return }
        guard pairedPhone(phone) != nil else {
            errorMessage = "Pair with \(label(for: phone)) first."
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
        for id in [currentPhoneID, link.peer, reconnect?.phoneID].compactMap({ $0 }) { autoConnectTried.insert(id) }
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
        let token = link.begin(peer: phoneID)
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
        resetSwitcher()
    }

    private func connectionChanged(_ state: PeerConnection.State, token: Int, failure: String?, tlsFailure: OSStatus?) {
        guard link.isCurrent(token), let peerID = link.peer else { return }
        let peer = savedName(peerID)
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
            reconnect = Reconnect(phoneID: peerID, assignments: assignments)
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
        resetSwitcher()
        scheduleReconnect()
        autoConnect()
    }

    private func checkTimeout(_ token: Int) {
        let peer = link.peer.map(savedName) ?? "The phone"
        guard link.timedOut(token) else { return }
        connection?.close()
        connection = nil
        gate = nil
        currentPhoneID = nil
        resetSwitcher()
        if reconnect == nil {
            errorMessage = "\(peer) didn't answer. Check that Screenshare is open on the phone, then try again."
        }
        scheduleReconnect()
    }

    /// Saved name for each paired phone ID.
    private var pairedNames: [String: String] {
        Dictionary(pairedPhones.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    private func candidates(_ phones: [Phone]) -> [NearbyList.Candidate] {
        phones.map {
            NearbyList.Candidate(name: $0.name, advertisedID: $0.advertisedID,
                                 firstSeen: phoneFirstSeen[$0.id] ?? .distantPast)
        }
    }

    /// What the menu shows: paired phones first, then a few others (see `NearbyList`), so fake
    /// adverts can't push the real phone or the rest of the menu off-screen, or pass for it.
    /// Everything is keyed by phone ID; names are only labels.
    var phoneListing: (rows: [PhoneRow], hidden: Int) {
        let pinned = Set([pairingState?.phoneID, connectingID, reconnect?.phoneID].compactMap { $0 })
        let listing = NearbyList.build(candidates(phones), paired: pairedNames, pinned: pinned)
        return (listing.rows.map { PhoneRow(phone: phones[$0.index], row: $0) }, listing.hiddenCount)
    }

    /// The phone's label in the menu ("⁨Name⁩ · 3fa2", or the saved name if paired), cleaned and
    /// isolated, for visible text.
    func label(for phone: Phone) -> String {
        phoneListing.rows.first { $0.id == phone.id }?.row.label ?? DeviceNaming.display(phone.name, fallback: NearbyList.unnamed)
    }

    /// The phone an automatic reconnect goes to: only the saved paired phone ID, never a name.
    private func reconnectTarget(_ r: Reconnect) -> Phone? {
        NearbyList.reconnectTarget(candidates(phones), phoneID: r.phoneID, paired: pairedNames).map { phones[$0] }
    }

    private func phonesChanged(_ results: [Phone]) {
        // Malformed IDs are fakes: drop them. Several phones may share a name; all are kept.
        let found = results.filter { $0.advertisedID.map(PairingCrypto.isValidID) ?? true }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        let keys = Set(found.map(\.id))
        let appeared = keys.subtracting(phones.map(\.id))
        let now = Date()
        phoneFirstSeen = phoneFirstSeen.filter { keys.contains($0.key) }
        for key in appeared where phoneFirstSeen[key] == nil { phoneFirstSeen[key] = now }
        phones = found
        // Forget auto-connect attempts for phones that went away, so they connect again when they're back.
        let present = Set(found.compactMap(\.phoneID))
        autoConnectTried.formIntersection(present)
        // The phone that dropped off is back (unlocked, back on Wi-Fi): reconnect right away.
        if var r = reconnect, appeared.contains(r.phoneID), link.phase == .idle, let phone = reconnectTarget(r) {
            r.backoff.reset()
            r.tries = 0
            reconnect = r
            reconnectTask?.cancel()
            open(phone)
            return
        }
        autoConnect()
    }

    /// Connects on its own to a paired phone that's nearby, once per time it shows up, so the
    /// phone is all you need: open Screenshare on it and pick a window there.
    private func autoConnect() {
        guard link.phase == .idle, connection == nil, reconnect == nil, pairingState == nil else { return }
        for peer in pairedPhones where !autoConnectTried.contains(peer.id) {
            // By paired phone ID only, the same way reconnects pick their phone (never by name).
            guard let index = NearbyList.reconnectTarget(candidates(phones), phoneID: peer.id, paired: pairedNames) else { continue }
            let phone = phones[index]
            guard incompatibility(phone) == nil else { continue }
            autoConnectTried.insert(peer.id)
            open(phone)
            return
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
                  let phone = self.reconnectTarget(r) else { return }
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
            errorMessage = "\(link.peer.map(savedName) ?? "The phone") sent something unexpected, so this Mac disconnected."
            disconnect()
            return
        }
        switch message {
        case .hello(let hello):
            // Shown cleaned and isolated (`DeviceNaming`), falling back to the saved name.
            let helloName = DeviceNaming.clean(hello.deviceName).map(DeviceNaming.isolated)
                ?? currentPhoneID.map(savedName) ?? "The phone"
            switch ProtocolCompatibility.check(peer: hello.protocolVersion) {
            case .compatible:
                break
            case .peerTooOld:
                errorMessage = "Update Screenshare on \(helloName) to connect to this Mac."
                disconnect()
                return
            case .peerTooNew:
                errorMessage = "\(helloName) has a newer Screenshare. Update Screenshare on this Mac."
                disconnect()
                return
            }
            guard link.established(token, deviceName: helloName) else { return }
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
            startWindowRefresh(token: token)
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
        case .requestWindowList:
            guard link.deviceName != nil else { return }
            sentWindowList = nil
            Task {
                await refreshWindows()
                guard link.isCurrent(token) else { return }
                publishWindowList()
            }
        case .showWindow(let paneID, let windowID):
            guard link.deviceName != nil else { return }
            showWindow(windowID, on: paneID)
        case .requestApps:
            guard link.deviceName != nil else { return }
            sendCatalog()
        case .launchApp(let paneID, let appID):
            guard link.deviceName != nil else { return }
            launch(appID, on: paneID, token: token)
        case .closeWindow(let windowID):
            guard link.deviceName != nil else { return }
            close(windowID, token: token)
        case .quitApp(let appID):
            guard link.deviceName != nil else { return }
            quit(appID, token: token)
        case .streamStarted, .streamStopped, .auth, .pairStart, .pairKey, .pairReveal, .pairConfirm, .pairReject,
             .windowList, .appIcon, .appCatalog:
            break
        }
    }

    /// The phone folded, unfolded or rotated: restart every stream at its pane's new size.
    private func apply(posture: Posture, panes newPanes: [PaneInfo]) {
        let newPanes = InputSanitizer.validPanes(newPanes)
        DebugLog.log("layout \(posture): " + newPanes.map(DebugLog.describe).joined(separator: "; "))
        let old = assignments
        self.posture = posture
        self.panes = newPanes
        for id in Array(active.keys) { stopStream(pane: id, notify: false) }
        assignments = Assignments.carry(old, to: newPanes.map(\.id), existing: Set(windows.map(\.windowID)))
        for pane in assignments.keys.sorted() { startStream(pane: pane) }
    }

    // MARK: - Window switcher (phone)

    /// The phone asked for a window on a pane: show it there and bring it to the front, so
    /// keystrokes from the phone go to it. Only windows in the current list, on panes the phone has.
    private func showWindow(_ windowID: CGWindowID, on paneID: Int) {
        guard panes.contains(where: { $0.id == paneID }),
              let window = windows.first(where: { $0.windowID == windowID }) else {
            // Stale ID (the window closed): send the list again so the phone catches up.
            sentWindowList = nil
            windowListChanged()
            return
        }
        if assignments[paneID] != windowID { assign(window, to: paneID) }
        active[paneID]?.control?.raise()
    }

    /// Refreshes the window list every few seconds while this connection lasts, so windows opened
    /// or closed on the Mac show up on the phone.
    private func startWindowRefresh(token: Int) {
        windowRefreshTask?.cancel()
        windowRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.link.isCurrent(token) else { return }
                await self.refreshWindows()
                try? await Task.sleep(for: Self.windowRefreshInterval)
            }
        }
    }

    private func resetSwitcher() {
        windowRefreshTask?.cancel()
        windowRefreshTask = nil
        sentWindowList = nil
        sentIcons = []
        catalog = [:]
    }

    /// Sends the list soon (once, however many changes come in together), so a teardown that
    /// clears assignments doesn't send a list on the way out.
    private func windowListChanged() {
        guard !windowListQueued else { return }
        windowListQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.windowListQueued = false
            self.publishWindowList()
        }
    }

    /// Sends the window list (and icons for apps the phone hasn't got yet) if it changed.
    private func publishWindowList() {
        guard let connection, link.deviceName != nil else { return }
        let paneOf = Dictionary(assignments.map { ($0.value, $0.key) }, uniquingKeysWith: min)
        let shown = windows.prefix(WindowSwitcher.maxWindows)
        let list = shown.map { w in
            SharedWindow(id: w.windowID,
                         app: w.owningApplication?.applicationName ?? "Window",
                         appID: Self.appID(w),
                         title: w.title ?? "",
                         pane: paneOf[w.windowID])
        }
        guard list != sentWindowList else { return }
        sentWindowList = list
        var icons: [(String, Data)] = []
        for w in shown {
            let id = Self.appID(w)
            guard !sentIcons.contains(id), sentIcons.count < WindowSwitcher.maxIcons else { continue }
            sentIcons.insert(id)
            if let pid = w.owningApplication?.processID, let icon = NSRunningApplication(processIdentifier: pid)?.icon,
               let png = Self.iconPNG(icon) { icons.append((id, png)) }
        }
        netQueue.async {
            for (id, png) in icons { connection.send(.control(.appIcon(appID: id, png: png))) }
            connection.send(.control(.windowList(list)))
        }
    }

    private static func appID(_ window: SCWindow) -> String {
        window.owningApplication?.bundleIdentifier ?? "pid.\(window.owningApplication?.processID ?? 0)"
    }

    // MARK: - Closing from the phone

    /// Closes a listed window with its close button.
    private func close(_ windowID: CGWindowID, token: Int) {
        guard let window = windows.first(where: { $0.windowID == windowID }),
              let pid = window.owningApplication?.processID else { return }
        let panesShowing = assignments.filter { $0.value == windowID }.map(\.key)
        // Reuse the pane's control if it's streaming (it knows the window's original size); else find it.
        let control = panesShowing.compactMap { active[$0]?.control }.first ?? WindowControl(pid: pid, windowID: window.windowID, frame: window.frame)
        if let pane = panesShowing.first { stopStream(pane: pane, notify: false) }
        guard control?.close() == true else {
            errorMessage = "Couldn't close that window. It may not have a close button."
            return
        }
        refill(panesShowing, preferring: Self.appID(window), token: token, after: .milliseconds(600))
    }

    /// Asks an app with a listed window to quit, as ⌘Q would.
    private func quit(_ appID: String, token: Int) {
        let appWindows = windows.filter { Self.appID($0) == appID }
        guard let pid = appWindows.first?.owningApplication?.processID,
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        let ids = Set(appWindows.map(\.windowID))
        let panesShowing = assignments.filter { ids.contains($0.value) }.map(\.key)
        for pane in panesShowing { stopStream(pane: pane, notify: false) }
        app.terminate()
        refill(panesShowing, preferring: nil, token: token, after: .seconds(1))
    }

    /// After a close or quit: refresh the list, then give each pane that lost its window another
    /// one (the same app's if it has one left, else the first not on another pane).
    private func refill(_ panes: [Int], preferring appID: String?, token: Int, after delay: Duration) {
        Task {
            try? await Task.sleep(for: delay)
            await refreshWindows()
            guard link.isCurrent(token) else { return }
            for pane in panes.sorted() {
                if let id = assignments[pane], windows.contains(where: { $0.windowID == id }) {
                    // Still open (the app asked to save, say): show it again.
                    startStream(pane: pane)
                    continue
                }
                assignments[pane] = nil
                let free = windows.filter { w in !assignments.values.contains(w.windowID) }
                let next = free.first { appID != nil && Self.appID($0) == appID } ?? free.first
                if let next { showWindow(next.windowID, on: pane) }
            }
            sentWindowList = nil
            publishWindowList()
        }
    }

    // MARK: - Opening apps (phone)

    /// Where installed apps are looked for (one level deep, plus Utilities).
    private static var applicationFolders: [URL] {
        let fm = FileManager.default
        var roots = fm.urls(for: .applicationDirectory, in: .localDomainMask)
            + fm.urls(for: .applicationDirectory, in: .userDomainMask)
        roots.append(URL(fileURLWithPath: "/System/Applications"))
        return roots.flatMap { [$0, $0.appendingPathComponent("Utilities")] }
    }

    /// The apps installed on this Mac: bundle ID, name and location, sorted by name.
    private static func installedApps() -> [(app: LaunchableApp, url: URL)] {
        let fm = FileManager.default
        let me = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var found: [(app: LaunchableApp, url: URL)] = []
        for folder in applicationFolders {
            guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for url in items where url.pathExtension == "app" {
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, id != me, !seen.contains(id) else { continue }
                seen.insert(id)
                let name = fm.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                found.append((LaunchableApp(appID: id, name: name), url))
            }
        }
        return Array(found.sorted { $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending }
            .prefix(WindowSwitcher.maxApps))
    }

    /// Sends the installed apps, with icons the phone doesn't have yet.
    private func sendCatalog() {
        guard let connection else { return }
        let apps = Self.installedApps()
        catalog = Dictionary(apps.map { ($0.app.appID, $0.url) }, uniquingKeysWith: { a, _ in a })
        var icons: [(String, Data)] = []
        for (app, url) in apps where !sentIcons.contains(app.appID) && sentIcons.count < WindowSwitcher.maxIcons {
            sentIcons.insert(app.appID)
            if let png = Self.iconPNG(NSWorkspace.shared.icon(forFile: url.path)) { icons.append((app.appID, png)) }
        }
        let list = apps.map(\.app)
        netQueue.async {
            for (id, png) in icons { connection.send(.control(.appIcon(appID: id, png: png))) }
            connection.send(.control(.appCatalog(list)))
        }
    }

    /// Opens an app from the catalog (or reopens it, so it makes a window if it has none), then
    /// shows its window on the pane once one appears.
    private func launch(_ appID: String, on paneID: Int, token: Int) {
        guard let url = catalog[appID], panes.contains(where: { $0.id == paneID }) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            Task { @MainActor in
                guard let self, self.link.isCurrent(token) else { return }
                if let error {
                    self.errorMessage = "Couldn't open \(url.deletingPathExtension().lastPathComponent): \(error.localizedDescription)"
                    return
                }
                await self.showFirstWindow(of: appID, on: paneID, token: token)
            }
        }
    }

    /// Waits up to 10 s for a window of the app, then shows it on the pane.
    private func showFirstWindow(of appID: String, on paneID: Int, token: Int) async {
        for _ in 0..<20 {
            await refreshWindows()
            guard link.isCurrent(token) else { return }
            // The frontmost window of the app comes first in SCShareableContent's order, but the list
            // is sorted for the phone; prefer the app's newest window (highest ID).
            if let window = windows.filter({ Self.appID($0) == appID }).max(by: { $0.windowID < $1.windowID }) {
                showWindow(window.windowID, on: paneID)
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// An icon as a small square PNG, or nil if it's too big to send.
    private static func iconPNG(_ icon: NSImage) -> Data? {
        let size = WindowSwitcher.iconPixels
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]), png.count <= WindowSwitcher.maxIconBytes else { return nil }
        return png
    }

    // MARK: - Windows

    func refreshWindows() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let me = Bundle.main.bundleIdentifier
            windows = content.windows
                .filter { $0.windowLayer == 0 && !($0.title ?? "").isEmpty && $0.frame.width > 120
                    && $0.owningApplication?.bundleIdentifier != me }
                // Stable order (by app, then window), so the phone's buttons don't move as windows are raised.
                .sorted { ($0.owningApplication?.applicationName ?? "", $0.windowID) < ($1.owningApplication?.applicationName ?? "", $1.windowID) }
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

    /// `reusing` is the window control of a stream being restarted at the window's new size: the
    /// window is already resized, and the control remembers its size from before Screenshare.
    private func startStream(pane paneID: Int, reusing reused: WindowControl? = nil) {
        guard let connection, let pane = panes.first(where: { $0.id == paneID }),
              let windowID = assignments[paneID],
              let window = windows.first(where: { $0.windowID == windowID }) else { return }

        var control: WindowControl? = reused
        var frame: CGRect? = reused?.frame ?? window.frame
        if reused == nil, let pid = window.owningApplication?.processID {
            control = WindowControl(pid: pid, windowID: window.windowID, frame: window.frame)
            let size = StreamTuning.windowSize(for: pane, textScale: textScale,
                                               hostScale: WindowControl.backingScale(for: window.frame))
            frame = control?.resize(to: CGSize(width: size.width, height: size.height)) ?? frame
            DebugLog.log("pane \(paneID) \(window.owningApplication?.applicationName ?? "?") window \(window.windowID): was \(DebugLog.describe(window.frame)), asked for \(DebugLog.fmt(size.width))x\(DebugLog.fmt(size.height)) pt, now \(DebugLog.describe(frame))\(control == nil ? " (no Accessibility window)" : "")")
        } else if reused != nil {
            DebugLog.log("pane \(paneID) restart window \(window.windowID) at \(DebugLog.describe(frame))")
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
        // A fill crop is worked out from the window's size, but apps finish resizing a moment after
        // they're asked to, and can be resized later (by the app or by hand). A crop larger than
        // the window shows it small in a corner. Keep re-reading the real size while this stream
        // runs, quickly at first, and fix the crop whenever it no longer matches.
        if pane.fill, let control {
            Task { [weak self, weak streamer] in
                var delay = 0.25
                while true {
                    try? await Task.sleep(for: .seconds(delay))
                    guard let self, let streamer, self.active[paneID]?.streamer === streamer else { return }
                    let actual = Self.crop(for: pane, windowFrame: control.frame)
                    if let actual, let shown = streamer.crop,
                       abs(actual.width - shown.width) > 1 || abs(actual.height - shown.height) > 1 {
                        // Moving the crop on a running capture isn't enough: it was set up for the
                        // window's old size, and shows the wrong part of it (cut off on two sides,
                        // black on the others). Start over from a fresh snapshot of the window.
                        DebugLog.log("pane \(paneID) window settled at \(DebugLog.describe(control.frame)); crop \(DebugLog.describe(shown)) -> \(DebugLog.describe(actual)), restarting")
                        await self.restartAtNewSize(pane: paneID, streamer: streamer)
                        return
                    }
                    delay = min(delay * 2, 2)
                }
            }
        }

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

    /// Restarts a pane's capture after its window changed size, keeping the window as it is now.
    private func restartAtNewSize(pane paneID: Int, streamer: WindowStreamer) async {
        guard let stream = active[paneID], stream.streamer === streamer else { return }
        active[paneID] = nil
        stream.injector.releaseAll()
        stream.streamer.stop()
        await refreshWindows()
        // Something else took the pane meanwhile (new layout, another window): leave it to that.
        guard active[paneID] == nil else { return }
        startStream(pane: paneID, reusing: stream.control)
    }

    private func stopStream(pane paneID: Int, notify: Bool) {
        guard let stream = active.removeValue(forKey: paneID) else { return }
        // Don't leave a button held on the Mac if this stops in the middle of a drag.
        stream.injector.releaseAll()
        stream.streamer.stop()
        stream.control?.restore()
        DebugLog.log("pane \(paneID) stopped\(stream.control == nil ? "" : ", window size restored")")
        if notify, let connection {
            netQueue.async { connection.send(.control(.streamStopped(paneID: paneID))) }
        }
    }
}
