import Foundation
import CoreBluetooth

/// The Bluetooth LE lane: finds FIPS phones nearby (Android with Myco or
/// sits-android, other iPhones running this lane) and carries the node's link
/// to them over L2CAP, relayed to the node in the packet tunnel.
///
/// Runs in the APP (CoreBluetooth background modes and the app's lifetime),
/// never in the tunnel. What goes on air: the FIPS service UUID, and our
/// L2CAP PSM on a readable GATT characteristic. No name, no key, no IP.
///
/// Directions today:
/// - We dial Android: yes (its PSM rides Service Data 0x9C90).
/// - Android dials us: no, until Android reads the GATT PSM fallback.
/// - iPhone <-> iPhone: yes (the dialer reads the GATT characteristic).
/// - Backgrounded, iOS moves our advert to the overflow area, so only our
///   own dialing works then.
public final class BLELane: NSObject, @unchecked Sendable {
    public struct Status: Equatable, Sendable {
        public var running = false
        /// "on", "off", "unauthorized", "unsupported", "resetting", "unknown".
        public var bluetooth = "unknown"
        /// The node answered hello (and has the radio instance).
        public var nodeReady = false
        public var nodeNote: String?
        public var psm: UInt16?
        public var advertising = false
        public var scanning = false
        public var links: [String] = []
        public var sessions = 0
        public var log: [String] = []
        public init() {}
    }

    public var onStatus: ((Status) -> Void)?
    public private(set) var status = Status()

    private let bridge: NodeBridge
    private let queue = DispatchQueue(label: "fipsradio.ble")
    private let linkQueue = DispatchQueue(label: "fipsradio.ble.link")
    private var central: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?
    private var book: LinkBook?
    private var node: NodeBridgeWire.NodeInfo?
    private var running = false
    private var helloTimer: DispatchSourceTimer?
    /// Hellos in a row that got no answer at all (2 s timeout each).
    private var missedHellos = 0
    private var rescanTimer: DispatchSourceTimer?

    /// Peripherals we're connecting to or linked with, by identifier.
    private var dialing: [UUID: Dial] = [:]
    /// No redial of a peripheral before this.
    private var cooldown: [UUID: Date] = [:]
    /// Centrals whose inbound session just ended: refused for a while.
    private var inboundCooldown: [UUID: Date] = [:]
    private var publishedPSM: UInt16?
    private var service: CBMutableService?
    /// Handed back by iOS on a relaunch. CoreBluetooth ignores commands
    /// until a manager is powered on, so restore only records them and
    /// `.poweredOn` acts on them (Tron M1).
    private var restoredPeripherals: [CBPeripheral] = []
    private var clearRestoredGATT = false

    private struct Dial {
        let peripheral: CBPeripheral
        var psm: UInt16?
        let started: Date
        var session: PeerSession?
    }

    static let fipsService = CBUUID(string: BLEWire.serviceUUID)
    static let psmData = CBUUID(string: BLEWire.psmServiceDataUUID16)
    static let psmChar = CBUUID(string: BLEWire.psmCharacteristicUUID)
    static let connectTimeout: TimeInterval = 15
    static let redialAfter: TimeInterval = 20
    static let rescanEvery: TimeInterval = 30
    static let logLines = 40
    /// State restoration: if iOS ends the app while it has Bluetooth work,
    /// it relaunches it in the background on the next event for these
    /// managers (needs the bluetooth-central/-peripheral background modes).
    static let centralRestoreID = "fipsradio.central"
    static let peripheralRestoreID = "fipsradio.peripheral"

    public init(bridge: NodeBridge = NodeBridge()) {
        self.bridge = bridge
        super.init()
    }

    // MARK: switch

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            status.running = true
            note("lane on")
            askNode()
        }
    }

    public func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            helloTimer?.cancel(); helloTimer = nil
            rescanTimer?.cancel(); rescanTimer = nil
            book?.closeAll("lane off")
            book = nil
            if let c = central {
                if c.state == .poweredOn { c.stopScan() }
                for d in dialing.values { c.cancelPeripheralConnection(d.peripheral) }
            }
            dialing = [:]
            restoredPeripherals = []; clearRestoredGATT = false
            if let pm = peripheralManager, pm.state == .poweredOn {
                pm.stopAdvertising()
                pm.removeAllServices()
                if let p = publishedPSM { pm.unpublishL2CAPChannel(p) }
            }
            publishedPSM = nil; service = nil
            central?.delegate = nil; central = nil
            peripheralManager?.delegate = nil; peripheralManager = nil
            node = nil
            let keep = status.log
            status = Status()
            status.log = keep
            note("lane off")
        }
    }

    // MARK: node

    /// Hello every 5 s for as long as the lane runs, not only until the
    /// node first answers: the radio instance binds `[::]:0`, so each tunnel
    /// restart moves it to a new port, and every relay made for the old one
    /// then sends into nothing and drops the engine's packets as strangers
    /// (S3). Seen on LogePhone 12-09: links opened and never confirmed.
    private func askNode() {
        guard running else { return }
        linkQueue.async { [self] in
            let info = bridge.hello()
            queue.async { [self] in
                guard running else { return }
                missedHellos = info == nil ? missedHellos + 1 : 0
                if let info, info.radioPort != nil {
                    nodeReady(info)
                } else if status.nodeReady, !Self.nodeGone(info, missed: missedHellos) {
                    // One slow or lost hello on a node that was up: keep the
                    // links, ask again in 5 s (Tron M1).
                } else {
                    if status.nodeReady, book != nil { book?.closeAll("node went away"); book = nil; refreshLinks() }
                    node = nil
                    status.nodeReady = false
                    status.nodeNote = info == nil ? "FIPS Node is off" : "Node needs a restart for Bluetooth"
                    publish()
                }
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now() + Self.helloEvery)
                t.setEventHandler { [weak self] in self?.askNode() }
                helloTimer?.cancel()
                helloTimer = t
                t.resume()
            }
        }
    }

    static let helloEvery: TimeInterval = 5
    /// Unanswered hellos in a row before a node that was up counts as gone:
    /// about 15 s. Fewer, and one busy moment in the tunnel would tear down
    /// every confirmed link.
    static let goneAfterMisses = 3

    /// Whether the node behind the bridge should count as gone. An answer
    /// without a radio port is definite (the node needs a restart); silence
    /// counts only after `goneAfterMisses` hellos in a row.
    static func nodeGone(_ info: NodeBridgeWire.NodeInfo?, missed: Int) -> Bool {
        if let info { return info.radioPort == nil }
        return missed >= goneAfterMisses
    }

    /// Whether the node behind the bridge is no longer the one the relays
    /// were made for: a new key, or the same key on a new radio port (a
    /// tunnel restart). Either way every open session is dead.
    static func nodeChanged(from old: NodeBridgeWire.NodeInfo?, to new: NodeBridgeWire.NodeInfo) -> Bool {
        guard let old else { return false }
        return old.pubkey != new.pubkey || old.radioPort != new.radioPort
    }

    private func nodeReady(_ info: NodeBridgeWire.NodeInfo) {
        let restarted = Self.nodeChanged(from: node, to: info)
        let first = node == nil
        node = info
        status.nodeReady = true
        status.nodeNote = nil
        if restarted { book?.closeAll("node restarted"); book = nil; refreshLinks() }
        guard first || restarted || book == nil else { return }
        if book == nil {
            let b = LinkBook(ourKey: info.pubkey) { [weak self] s, key, done in self?.linkToNode(s, key, done) }
            b.onChange = { [weak self] in self?.queue.async { self?.refreshLinks() } }
            b.log = { [weak self] line in self?.queue.async { self?.note(line) } }
            book = b
        }
        if central == nil {
            central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false,
                                                                               CBCentralManagerOptionRestoreIdentifierKey: Self.centralRestoreID])
        }
        if peripheralManager == nil {
            peripheralManager = CBPeripheralManager(delegate: self, queue: queue, options: [CBPeripheralManagerOptionShowPowerAlertKey: false,
                                                                                            CBPeripheralManagerOptionRestoreIdentifierKey: Self.peripheralRestoreID])
        }
        note("node \(info.npub.prefix(14))… radio port \(info.radioPort.map(String.init) ?? "-")")
        publish()
    }

    /// Off the CB queue: make the relay, ask the node to dial it.
    private func linkToNode(_ s: PeerSession, _ key: [UInt8], _ done: @escaping (EngineLink?) -> Void) {
        guard let npub = Npub.encode(key) else { done(nil); return }
        linkQueue.async { [self] in
            // Ask now rather than trust the cached port: a restart may have
            // moved it since the last hello. A mismatch is left to askNode,
            // which closes every session made for the old node.
            let known = queue.sync { node }
            // No answer is not a change: fall back to what we knew, and let
            // askNode catch a real move within 5 s (Tron S1).
            let info = bridge.hello() ?? known
            if let info, Self.nodeChanged(from: known, to: info) {
                queue.async { self.note("node changed, redial later") }
                done(nil); return
            }
            guard let rp = info?.radioPort, let relay = RadioRelay(enginePort: rp) else {
                queue.async { self.note("no relay for \(npub.prefix(14))…") }
                done(nil); return
            }
            // askNode may have closed the session while we asked.
            guard s.state == .identified else { relay.close(); done(nil); return }
            let rc = bridge.dial(npub: npub, relayPort: relay.port)
            guard rc == 0 else {
                queue.async { self.note("node dial \(npub.prefix(14))… rc \(rc.map(String.init) ?? "none")") }
                relay.close(); done(nil); return
            }
            done(relay)
            confirm(s, npub: npub, relayPort: relay.port, attempt: 0)
        }
    }

    static let confirmWithin = 15     // seconds, one check per second
    static let liveEvery: TimeInterval = 30

    /// On linkQueue. The node must confirm `npub` as an authenticated peer
    /// over THIS relay within `confirmWithin` s, or the session closes: a
    /// fake advertiser (or a claimed key) can't hold a slot (Tron M2). Once
    /// confirmed, a liveness check every 30 s closes a session whose link
    /// the node lost twice in a row.
    private func confirm(_ s: PeerSession, npub: String, relayPort: UInt16, attempt: Int, misses: Int = 0) {
        guard s.state == .linked else { return }
        let up = bridge.linked(npub: npub, relayPort: relayPort) ?? false
        if !s.confirmed {
            if up {
                s.markConfirmed()
                queue.async { self.note("confirmed \(npub.prefix(14))… \(s.tag)"); self.refreshLinks() }
                linkQueue.asyncAfter(deadline: .now() + Self.liveEvery) { [weak self, weak s] in
                    guard let self, let s else { return }
                    self.confirm(s, npub: npub, relayPort: relayPort, attempt: 0)
                }
            } else if attempt + 1 >= Self.confirmWithin {
                s.close("node never confirmed the peer")
            } else {
                linkQueue.asyncAfter(deadline: .now() + 1) { [weak self, weak s] in
                    guard let self, let s else { return }
                    self.confirm(s, npub: npub, relayPort: relayPort, attempt: attempt + 1)
                }
            }
            return
        }
        let m = up ? 0 : misses + 1
        if m >= 2 { s.close("node lost the link"); return }
        linkQueue.asyncAfter(deadline: .now() + Self.liveEvery) { [weak self, weak s] in
            guard let self, let s else { return }
            self.confirm(s, npub: npub, relayPort: relayPort, attempt: 0, misses: m)
        }
    }

    // MARK: status

    private func note(_ line: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        status.log.append("\(f.string(from: Date())) \(line)")
        if status.log.count > Self.logLines { status.log.removeFirst(status.log.count - Self.logLines) }
        publish()
    }

    private func refreshLinks() {
        status.links = book?.linkedNpubs ?? []
        status.sessions = book?.count ?? 0
        publish()
    }

    private func publish() {
        let s = status
        DispatchQueue.main.async { [weak self] in self?.onStatus?(s) }
    }

    static func name(_ s: CBManagerState) -> String {
        switch s {
        case .poweredOn: "on"
        case .poweredOff: "off"
        case .unauthorized: "unauthorized"
        case .unsupported: "unsupported"
        case .resetting: "resetting"
        default: "unknown"
        }
    }

    // MARK: scanning

    private func startScan() {
        guard running, let c = central, c.state == .poweredOn else { return }
        c.scanForPeripherals(withServices: [Self.fipsService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        status.scanning = true
        if rescanTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + Self.rescanEvery, repeating: Self.rescanEvery)
            t.setEventHandler { [weak self] in self?.rescan() }
            rescanTimer = t
            t.resume()
        }
        publish()
    }

    /// A fresh scan sees rotated addresses again; also expires stuck dials.
    private func rescan() {
        guard running, let c = central, c.state == .poweredOn else { return }
        let now = Date()
        for (id, d) in dialing where d.session == nil && now.timeIntervalSince(d.started) > Self.connectTimeout {
            c.cancelPeripheralConnection(d.peripheral)
            endDial(id, "connect timed out")
        }
        cooldown = cooldown.filter { $0.value > now }
        inboundCooldown = inboundCooldown.filter { $0.value > now }
        c.stopScan()
        c.scanForPeripherals(withServices: [Self.fipsService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func endDial(_ id: UUID, _ why: String) {
        guard dialing.removeValue(forKey: id) != nil else { return }
        cooldown[id] = Date().addingTimeInterval(Self.redialAfter)
        note("dial \(id.uuidString.prefix(8)) ended: \(why)")
    }

    private func openChannel(_ p: CBPeripheral, psm: UInt16) {
        dialing[p.identifier]?.psm = psm
        p.openL2CAPChannel(CBL2CAPPSM(psm))
    }

    // MARK: advertising

    private func startPeripheral() {
        guard running, let pm = peripheralManager, pm.state == .poweredOn, publishedPSM == nil else { return }
        pm.publishL2CAPChannel(withEncryption: false)
    }
}

// MARK: - CBCentralManagerDelegate, CBPeripheralDelegate

extension BLELane: CBCentralManagerDelegate, CBPeripheralDelegate {
    /// Relaunched by iOS: L2CAP channels don't survive a relaunch, so the
    /// connections it hands back are dropped and the scan dials afresh. This
    /// runs before the manager is powered on, when commands are ignored, so
    /// it only records them; `.poweredOn` cancels them.
    public func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        RadioWake.poke()
        restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        let n = restoredPeripherals.count
        note("restored by iOS (\(n) peripheral\(n == 1 ? "" : "s") to drop)")
    }

    public func centralManagerDidUpdateState(_ c: CBCentralManager) {
        RadioWake.poke()
        status.bluetooth = Self.name(c.state)
        if c.state == .poweredOn {
            if !restoredPeripherals.isEmpty {
                for p in restoredPeripherals { c.cancelPeripheralConnection(p) }
                note("dropped \(restoredPeripherals.count) restored peripheral(s)")
                restoredPeripherals = []
            }
            startScan()
        } else {
            status.scanning = false
            for id in Array(dialing.keys) { endDial(id, "bluetooth \(status.bluetooth)") }
            publish()
        }
    }

    public func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                               advertisementData ad: [String: Any], rssi: NSNumber) {
        RadioWake.poke()
        guard running, let book, book.hasRoom else { return }
        let id = p.identifier
        guard dialing[id] == nil, (cooldown[id] ?? .distantPast) <= Date() else { return }
        let sd = ad[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        let psm = BLEWire.decodePSM(sd?[Self.psmData])
        dialing[id] = Dial(peripheral: p, psm: psm, started: Date(), session: nil)
        p.delegate = self
        c.connect(p, options: nil)
        note("found \(id.uuidString.prefix(8)) psm \(psm.map(String.init) ?? "via GATT") rssi \(rssi)")
    }

    public func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        RadioWake.poke()
        guard let d = dialing[p.identifier] else { c.cancelPeripheralConnection(p); return }
        if let psm = d.psm { openChannel(p, psm: psm) } else { p.discoverServices([Self.fipsService]) }
    }

    public func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        RadioWake.poke()
        endDial(p.identifier, "connect failed \(error?.localizedDescription ?? "")")
    }

    public func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        RadioWake.poke()
        let s = dialing[p.identifier]?.session
        endDial(p.identifier, "disconnected")
        s?.close("disconnected")
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == Self.fipsService }) else {
            central?.cancelPeripheralConnection(p); endDial(p.identifier, "no FIPS service"); return
        }
        p.discoverCharacteristics([Self.psmChar], for: svc)
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor svc: CBService, error: Error?) {
        guard let ch = svc.characteristics?.first(where: { $0.uuid == Self.psmChar }) else {
            central?.cancelPeripheralConnection(p); endDial(p.identifier, "no PSM characteristic"); return
        }
        p.readValue(for: ch)
    }

    public func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard ch.uuid == Self.psmChar, dialing[p.identifier] != nil else { return }
        guard let psm = BLEWire.decodePSM(ch.value) else {
            central?.cancelPeripheralConnection(p); endDial(p.identifier, "bad PSM"); return
        }
        openChannel(p, psm: psm)
    }

    public func peripheral(_ p: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        RadioWake.poke()
        let id = p.identifier
        guard running, let book, let node, let channel, error == nil, dialing[id] != nil else {
            central?.cancelPeripheralConnection(p)
            endDial(id, "L2CAP open failed \(error?.localizedDescription ?? "")")
            return
        }
        let s = PeerSession(channel: L2CAPByteChannel(channel: channel, keepAlive: p), direction: .outbound,
                            ourKey: node.pubkey, tag: "out \(id.uuidString.prefix(8))")
        dialing[id]?.session = s
        // The end hook goes in before start(), so no close slips past it and
        // leaves a dial rescan never expires (Tron S1). Ending sets the
        // peripheral's cooldown.
        book.add(s) { [weak self, weak s] why in
            self?.queue.async {
                guard let self, let d = self.dialing[id], d.session == nil || d.session === s else { return }
                self.central?.cancelPeripheralConnection(d.peripheral)
                self.endDial(id, why)
            }
        }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension BLELane: CBPeripheralManagerDelegate {
    /// Relaunched by iOS: the restored service carries an old PSM that no
    /// longer exists. Commands are ignored before power-on, so this only
    /// flags it; `.poweredOn` clears it before publishing afresh.
    public func peripheralManager(_ pm: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        RadioWake.poke()
        clearRestoredGATT = true
        note("restored by iOS (advert to clear)")
    }

    public func peripheralManagerDidUpdateState(_ pm: CBPeripheralManager) {
        RadioWake.poke()
        if pm.state == .poweredOn {
            if clearRestoredGATT {
                pm.stopAdvertising()
                pm.removeAllServices()
                clearRestoredGATT = false
                note("restored advert cleared")
            }
            startPeripheral()
        } else {
            publishedPSM = nil; service = nil
            status.advertising = false; status.psm = nil
            publish()
        }
    }

    public func peripheralManager(_ pm: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
        guard running, error == nil else { note("L2CAP publish failed \(error?.localizedDescription ?? "")"); return }
        publishedPSM = psm
        status.psm = psm
        // The PSM on a readable characteristic: iOS can't put it in Service Data.
        let ch = CBMutableCharacteristic(type: Self.psmChar, properties: [.read],
                                         value: BLEWire.encodePSM(psm), permissions: [.readable])
        let svc = CBMutableService(type: Self.fipsService, primary: true)
        svc.characteristics = [ch]
        service = svc
        pm.add(svc)
    }

    public func peripheralManager(_ pm: CBPeripheralManager, didAdd svc: CBService, error: Error?) {
        guard running, error == nil else { note("GATT add failed \(error?.localizedDescription ?? "")"); return }
        // Service UUID only: no local name, no key, no address.
        pm.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.fipsService]])
    }

    public func peripheralManagerDidStartAdvertising(_ pm: CBPeripheralManager, error: Error?) {
        status.advertising = error == nil
        note(error == nil ? "advertising, PSM \(publishedPSM.map(String.init) ?? "-")" : "advertise failed \(error!.localizedDescription)")
    }

    public func peripheralManager(_ pm: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        RadioWake.poke()
        guard running, let book, let node, let channel, error == nil else { return }
        let central = channel.peer.identifier
        let byteChannel = L2CAPByteChannel(channel: channel, keepAlive: nil)
        if let until = inboundCooldown[central], until > Date() {
            byteChannel.close()
            return
        }
        let s = PeerSession(channel: byteChannel, direction: .inbound,
                            ourKey: node.pubkey, tag: "in \(central.uuidString.prefix(8))")
        book.add(s) { [weak self] why in
            guard why != "lane off" else { return }
            self?.queue.async { self?.inboundCooldown[central] = Date().addingTimeInterval(Self.redialAfter) }
        }
    }
}
