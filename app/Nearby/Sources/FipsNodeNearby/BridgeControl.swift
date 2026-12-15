import Foundation
import Darwin
import CryptoKit

/// The bridge port: lets an app that carries the radio hop for the node
/// (an event app open on screen, using Multipeer) hook into it with no
/// pasting. A UDP socket on 127.0.0.1:4240 inside the tunnel, loopback only.
///
///     app -> {"v":1,"op":"hello"}
///     node <- {"v":1,"op":"node","npub":"<MESH npub>","udp":<engine port>}
///     app -> {"v":1,"op":"dial","npub":"<neighbour npub>","port":<relay port>}
///     node <- {"v":1,"op":"dial","npub":"…","rc":0}
///
/// Any request may also carry `"app":"<name or bundle id>"` (optional, at
/// most 64 characters kept): the node lists who has talked to it on Home's
/// "Apps using this node" (``BridgeAppLog``). It changes no answer.
///
/// Radio lane (app/Radio, FipsRadioLanes: Bluetooth LE). The hello answer
/// also carries `"radio":<port>`, the node's non-accepting UDP instance
/// (`RadioTransport`, `[::]`, mtu 1400). A dial with `"lane":"radio"` makes the
/// engine dial `[::1]:<port>` from that instance (`udp/radio`), so a radio
/// link never shares the internet socket and the internet never uses it:
///
///     app -> {"v":1,"op":"dial","lane":"radio","npub":"…","port":<relay port>}
///     app -> {"v":1,"op":"linked","npub":"…","port":<relay port>}
///     node <- {"v":1,"op":"linked","npub":"…","port":<relay port>,"up":true}
///
/// `linked` answers whether `npub` is an authenticated peer whose active
/// link runs through `[::1]:<port>`: the lane closes a BLE session the
/// engine never confirms (a fake advertiser can't hold a slot), and never
/// lets a new one evict a confirmed one. Radio dials have their own limiter,
/// so a BLE device cycling keys can't starve AWDL / bridge-app dials.
///
/// `dial` makes the engine connect to `npub` at `127.0.0.1:<port>` right
/// away (a runtime peer, never written to the YAML), so the link is up in
/// about a second instead of after a pasted peer link and the engine's
/// backoff. The npub is the node's MESH key, never an account key.
///
/// Any app on the phone can reach 127.0.0.1, so: ports only from the bridge
/// range, at most `maxPeers` distinct neighbours per node run, one dial per
/// npub per `minRedial`, and a global rate cap. Noise still decides who the
/// link is with: a wrong npub never completes a handshake.
///
/// Client contract (docs/BRIDGE_CONTRACT.md): any app can ask whether the
/// node is up and what it is, and turn a name into its mesh address, the way
/// fips-android's `org.fips.client` does with `Status` / `Resolve`. Replies
/// carry Android's `ok` / `addr` / `registered` keys too:
///
///     app -> {"v":1,"op":"status"}
///     node <- {"v":1,"op":"status","ok":"status","running":true,"npub":"…","address":"fd…",
///              "mtu":1280,"dns_server":"fd00::53","uptime_s":93,"peers":[{"npub":"…",…}],"peers_total":1}
///     app -> {"v":1,"op":"resolve","name":"<npub>.fips"}      (or "npub":"<npub>")
///     node <- {"v":1,"op":"resolve","ok":"resolved","npub":"…","name":"<npub>.fips",
///              "addr":"fd…","registered":true}
///
/// Both answer from one snapshot (status JSON + show_peers) taken at most
/// once a second, like `hello`, so a flood never costs more engine calls.
///
/// An app that serves the mesh opens its port, as with `org.fips.client`
/// `listen(port)` on Android (``BridgeListens``). On the Mac only a port the
/// app serves on the node's mesh address opens (``MeshPortGate``):
///
///     app -> {"v":1,"op":"listen","port":8080,"app":"Nostr Vault"}
///     node <- {"v":1,"op":"listen","ok":"listening","port":8080}
///     app -> {"v":1,"op":"unlisten","port":8080,"app":"Nostr Vault"}
///     node <- {"v":1,"op":"unlisten","ok":"unlistened","port":8080}
///
/// New flows to a listened port then pass the inbound filter from any mesh
/// node; the app gates who it serves.
public enum BridgeControl {
    public static let port: UInt16 = 4240
    public static let relayPorts: ClosedRange<UInt16> = 42100...42899

    public enum Request: Equatable {
        case hello
        case dial(npub: String, port: UInt16)
        /// A radio relay on [::1], dialed from the `radio` UDP instance.
        case dialRadio(npub: String, port: UInt16)
        /// Is `npub` an authenticated peer over the radio relay at `port`?
        case linked(npub: String, port: UInt16)
        /// Is the node up, its npub / fd address, its peers.
        case status
        /// The mesh address of `npub` (from `<npub>.fips` or a bare npub).
        case resolve(npub: String)
        /// A resolve whose name isn't a valid `<npub>.fips`: answered with an error.
        case badName
        /// Open `port` to new flows from any mesh node (``BridgeListens``).
        case listen(port: UInt16)
        /// Close it again.
        case unlisten(port: UInt16)
        /// A listen / unlisten without a port that fits a u16: answered with an error.
        case badPort(op: String)
        /// A one-use 127.0.0.1 port spliced to `npub:port` over the mesh, behind
        /// a strict token (fipsnode `FipsNodeStream`, rust/src/stream.rs).
        case stream(npub: String, port: UInt16)
    }

    public static func parse(_ d: Data) -> Request? { parseWithApp(d)?.request }

    /// The request and its optional `"app"` field (``BridgeAppLog/name(_:)``),
    /// "" when the app didn't name itself.
    public static func parseWithApp(_ d: Data) -> (request: Request, app: String)? {
        guard d.count <= 512, let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let req = request(o) else { return nil }
        return (req, BridgeAppLog.name(o["app"]))
    }

    private static func request(_ o: [String: Any]) -> Request? {
        guard (o["v"] as? NSNumber)?.intValue == 1, let op = o["op"] as? String else { return nil }
        switch op {
        case "hello": return .hello
        case "status": return .status
        case "resolve":
            guard let name = (o["name"] as? String) ?? (o["npub"] as? String) else { return .badName }
            return MeshName.npub(of: name).map { .resolve(npub: $0) } ?? .badName
        case "listen", "unlisten":
            guard let n = o["port"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  let p = UInt16(exactly: n.doubleValue) else { return .badPort(op: op) }
            return op == "listen" ? .listen(port: p) : .unlisten(port: p)
        case "stream":
            guard let name = o["npub"] as? String, let n = MeshName.npub(of: name) else { return .badName }
            guard let num = o["port"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
                  let p = UInt16(exactly: num.doubleValue), p > 0 else { return .badPort(op: op) }
            return .stream(npub: n, port: p)
        case "dial", "linked":
            guard let n = o["npub"] as? String, NearbyAdvert.isNpub(n),
                  let p = (o["port"] as? NSNumber)?.intValue, p >= Int(relayPorts.lowerBound), p <= Int(relayPorts.upperBound)
            else { return nil }
            if op == "linked" { return o["lane"] == nil ? .linked(npub: n, port: UInt16(p)) : nil }
            switch o["lane"] as? String {
            case nil: return .dial(npub: n, port: UInt16(p))
            case "radio": return .dialRadio(npub: n, port: UInt16(p))
            default: return nil
            }
        default: return nil
        }
    }

    /// The `stream` answer: the node's offer, or why not.
    static func streamReply(rc: Int32, text: String, npub: String, port: UInt16) -> Data {
        guard rc == 0, let o = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let p = o["port"] as? NSNumber, let t = o["token"] as? String, let r = o["proof"] as? String else {
            return reply(["op": "stream", "error": rc == -3 ? "not_connected" : "refused", "message": text, "npub": npub, "port": Int(port)])
        }
        return reply(["op": "stream", "ok": "stream", "npub": npub, "port": Int(port), "local": p, "token": t, "proof": r])
    }

    static func reply(_ o: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: o.merging(["v": 1]) { a, _ in a }, options: [.sortedKeys])) ?? Data()
    }

    /// The dial address for a bridge relay, or nil when it isn't one.
    static func relayAddress(_ port: UInt16) -> String? { relayPorts.contains(port) ? "127.0.0.1:\(port)" : nil }

    /// The dial address for a radio relay on [::1], or nil when it isn't one.
    static func radioRelayAddress(_ port: UInt16) -> String? { relayPorts.contains(port) ? "[::1]:\(port)" : nil }
}

/// Who may be dialed now (pure, tested).
///
/// A slot is a neighbour dialed in the last `slotTTL` seconds; it frees by
/// itself, so a full table never locks out new phones for the rest of the
/// run (Tron M2). Only accepted dials count toward the per-second cap, so
/// refused junk can't starve real dials.
public struct BridgeLimiter: Equatable {
    public static let maxPeers = 16
    public static let minRedial: TimeInterval = 2
    public static let slotTTL: TimeInterval = 60
    public static let perSecond = 20

    public enum Verdict: Equatable { case ok, tooSoon, full, rateLimited, own }

    private(set) var lastDial: [String: Date] = [:]
    private var windowStart = Date.distantPast
    private var inWindow = 0

    public init() {}

    public mutating func check(npub: String, own: String?, now: Date) -> Verdict {
        if npub == own { return .own }
        lastDial = lastDial.filter { now.timeIntervalSince($0.value) < Self.slotTTL }
        if let last = lastDial[npub], now.timeIntervalSince(last) < Self.minRedial { return .tooSoon }
        if lastDial[npub] == nil, lastDial.count >= Self.maxPeers { return .full }
        if now.timeIntervalSince(windowStart) >= 1 { windowStart = now; inWindow = 0 }
        guard inWindow < Self.perSecond else { return .rateLimited }
        inWindow += 1
        lastDial[npub] = now
        return .ok
    }

    /// A node restart forgets its runtime peers: start over.
    public mutating func reset() { self = BridgeLimiter() }
}

/// The node's answer to `hello`, refreshed at most once a second (Tron M1:
/// a hello must never cost an engine call of its own).
struct NodeInfoCache: Equatable {
    static let maxAge: TimeInterval = 1
    var reply: Data?
    var at = Date.distantPast
    var refreshing = false

    /// Whether a refresh should start now.
    mutating func needsRefresh(now: Date) -> Bool {
        guard !refreshing, now.timeIntervalSince(at) >= Self.maxAge else { return false }
        refreshing = true
        return true
    }

    mutating func store(_ d: Data, now: Date) { reply = d; at = now; refreshing = false }
}

/// The socket half, in the tunnel next to the node.
///
/// Threads: the socket queue only parses, limits and answers from the cache;
/// every engine call (status, transports, connect) runs on ONE serial queue
/// with a bounded backlog, so no burst of packets can pile up blocked threads.
public final class BridgeControlService: @unchecked Sendable {
    static let maxBacklog = 16
    static let maxWaiters = 8

    private let engine: NearbyEngine
    private let queue = DispatchQueue(label: "fipsnode.bridge")
    private let engineQueue = DispatchQueue(label: "fipsnode.bridge.engine")
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var limiter = BridgeLimiter()
    /// Radio (BLE) dials: their own budget (Tron S2).
    private var radioLimiter = BridgeLimiter()
    private var cache = NodeInfoCache()
    private var waiters: [sockaddr_in] = []
    private var backlog = 0
    private let port: UInt16
    /// The client contract's view (status + resolve), its own 1 s cache.
    private let readSnapshot: () -> BridgeSnapshot
    private var snapshotCache = NodeInfoCache()
    private var snapshot = BridgeSnapshot.stopped
    private var snapshotWaiters: [(to: sockaddr_in, req: BridgeControl.Request)] = []
    /// Who has talked to the bridge this run (Home's "Apps using this node").
    private var appLog = BridgeAppLog()
    /// Only the client contract (`status`, `resolve`), plus `listen` and
    /// `unlisten` when there is a `listenGate`: `hello`, `dial` and `linked`
    /// get no reply, as an unknown op would. The Mac tunnel opens the bridge
    /// this way: it carries no radio hop, so nothing on the Mac may make its
    /// node dial.
    private let contractOnly: Bool
    /// Why a port may not be listened now, or nil (the Mac: ``MeshPortGate``,
    /// since any local process could name another program's port, AirPlay's
    /// 7000, a dev server). Asked before every new listen and again for every
    /// held port each ``MeshPortGate/recheckEvery`` seconds; a port that fails
    /// a recheck is closed. nil: no gate (iPhone and iPad, where the sandbox
    /// is the gate).
    private let listenGate: ((UInt16) -> String?)?
    private var recheck: DispatchSourceTimer?
    /// Ports apps listen on (``BridgeListens``), and the push to the firewall
    /// (`FipsNodeSetListenPorts`: 0, or negative when no node runs).
    private var listens = BridgeListens()
    private let setListenPorts: ([UInt16]) -> Int32
    /// `FipsNodeStream`, or nil when this bridge offers no streams.
    private let openStream: ((String, UInt16) -> (rc: Int32, text: String))?

    public convenience init(node: NearbyNode, port: UInt16 = BridgeControl.port, contractOnly: Bool = false,
                            listenGate: ((UInt16) -> String?)? = nil) {
        self.init(engine: FipsNodeEngine(node: node), port: port, contractOnly: contractOnly,
                  setListenPorts: node.setListenPorts ?? { _ in -3 }, listenGate: listenGate,
                  openStream: node.stream) {
            let status = node.statusJSON()
            let running = status.flatMap { FipsNodeEngine.parseStatus($0) }?.running ?? false
            return BridgeSnapshot.make(status: status, peers: running ? node.control("show_peers", nil, 2000) : nil)
        }
    }

    init(engine: NearbyEngine, port: UInt16 = BridgeControl.port, contractOnly: Bool = false,
         setListenPorts: @escaping ([UInt16]) -> Int32 = { _ in -3 },
         listenGate: ((UInt16) -> String?)? = nil,
         openStream: ((String, UInt16) -> (rc: Int32, text: String))? = nil,
         snapshot: @escaping () -> BridgeSnapshot = { .stopped }) {
        self.openStream = openStream
        self.engine = engine
        self.port = port
        self.contractOnly = contractOnly
        self.listenGate = listenGate
        self.setListenPorts = setListenPorts
        self.readSnapshot = snapshot
    }

    /// After the node is up. Idempotent.
    public func start() {
        queue.async { [self] in
            guard fd < 0 else { return }
            limiter.reset(); radioLimiter.reset(); cache = NodeInfoCache(); waiters = []
            snapshotCache = NodeInfoCache(); snapshot = .stopped; snapshotWaiters = []
            // A new tunnel run: the node's firewall starts with no listens, so the table does too.
            listens.reset()
            let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard s >= 0 else { return }
            var a = NearbyRelay.loopback(port: port)
            let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard rc == 0 else { NearbyLog.line("bridge bind 127.0.0.1:\(port) failed errno \(errno)"); close(s); return }
            _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL) | O_NONBLOCK)
            fd = s
            let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
            src.setEventHandler { [weak self] in self?.drain() }
            src.setCancelHandler { close(s) }
            src.resume()
            source = src
            if listenGate != nil {
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now() + MeshPortGate.recheckEvery, repeating: MeshPortGate.recheckEvery)
                t.setEventHandler { [weak self] in self?.recheckListens() }
                t.resume()
                recheck = t
            }
            NearbyLog.line("bridge port 127.0.0.1:\(port) open")
        }
    }

    /// `{"apps":[…]}`: who has talked to the bridge since the tunnel started.
    public func appsJSON() -> Data { queue.sync { appLog.json() } }

    public func stop() {
        queue.async { [self] in
            source?.cancel(); source = nil; fd = -1
            recheck?.cancel(); recheck = nil
        }
    }

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 600)
        while fd >= 0 {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            guard n > 0 else { return }
            guard from.sin_addr.s_addr == inet_addr("127.0.0.1") else { continue }
            guard let (req, app) = BridgeControl.parseWithApp(Data(buf[0..<n])) else { continue }
            handle(req, app: app, from: from)
        }
    }

    /// On `queue`.
    private func handle(_ req: BridgeControl.Request, app: String, from: sockaddr_in) {
        if contractOnly {
            switch req {
            case .status, .resolve, .badName, .stream: break
            case .listen, .unlisten, .badPort: if listenGate == nil { return }
            case .hello, .dial, .dialRadio, .linked: return
            }
        }
        appLog.record(app, now: Date())
        switch req {
        case .hello:
            let now = Date()
            if let r = cache.reply, now.timeIntervalSince(cache.at) < 30 {
                send(r, to: from)            // answer from the cache, even if a refresh is due
            } else if waiters.count < Self.maxWaiters {
                waiters.append(from)         // first hello (or a long-idle node): answer after the refresh
            }
            if cache.needsRefresh(now: now) { refreshInfo() }
        case let .dial(npub, port):
            dial(npub: npub, address: BridgeControl.relayAddress(port), radio: false, from: from)
        case let .dialRadio(npub, port):
            dial(npub: npub, address: BridgeControl.radioRelayAddress(port), radio: true, from: from)
        case .badName:
            send(BridgeControl.badName(), to: from)
        case let .badPort(op):
            send(BridgeControl.reply(["op": op, "error": "invalid_input", "message": "port must be 0-65535"]), to: from)
        case let .listen(port):
            send(listen(port: port, app: app), to: from)
        case let .stream(npub, port):
            guard let openStream else {
                send(BridgeControl.reply(["op": "stream", "error": "unsupported", "message": "this node offers no streams"]), to: from); return
            }
            guard backlog < Self.maxBacklog else {
                send(BridgeControl.reply(["op": "stream", "error": "busy", "message": "try again"]), to: from); return
            }
            backlog += 1
            // Off the bridge queue: the node first asks its .fips responder (≤ 0.5 s).
            engineQueue.async { [self] in
                let (rc, text) = openStream(npub, port)
                queue.async { [self] in
                    backlog -= 1
                    NearbyLog.line("bridge stream \(npub.prefix(12))… :\(port) (\(app.isEmpty ? "unnamed app" : app)) rc \(rc)")
                    send(BridgeControl.streamReply(rc: rc, text: text, npub: npub, port: port), to: from)
                }
            }
        case let .unlisten(port):
            if listens.unlisten(port: port, app: app) {
                let rc = setListenPorts(listens.listened)
                NearbyLog.line("bridge unlisten \(port) (\(app.isEmpty ? "unnamed app" : app)) rc \(rc)")
            }
            send(BridgeControl.reply(["op": "unlisten", "ok": "unlistened", "port": Int(port)]), to: from)
        case .status, .resolve:
            let now = Date()
            if snapshotCache.reply != nil, now.timeIntervalSince(snapshotCache.at) < 30 {
                answer(req, from: snapshot, to: from)
            } else if snapshotWaiters.count < Self.maxWaiters {
                snapshotWaiters.append((from, req))
            }
            if snapshotCache.needsRefresh(now: now) { refreshSnapshot() }
        case let .linked(npub, port):
            guard let address = BridgeControl.radioRelayAddress(port), backlog < Self.maxBacklog else {
                send(BridgeControl.reply(["op": "linked", "npub": npub, "port": Int(port), "up": false, "why": "busy"]), to: from); return
            }
            backlog += 1
            engineQueue.async { [self] in
                let up = engine.radioLinked(npub: npub, address: address)
                queue.async { [self] in
                    backlog -= 1
                    send(BridgeControl.reply(["op": "linked", "npub": npub, "port": Int(port), "up": up]), to: from)
                }
            }
        }
    }

    /// On `queue`. The firewall gets the whole table; if no node takes it, the
    /// listen is undone, so the table never claims a port the filter shuts.
    private func listen(port: UInt16, app: String) -> Data {
        if let listenGate, listens.holders[port] == nil, BridgeListens.allowed(port), let why = listenGate(port) {
            NearbyLog.line("bridge listen \(port) (\(app.isEmpty ? "unnamed app" : app)) refused: \(why)")
            return BridgeControl.reply(["op": "listen", "error": "permission_denied", "message": why, "port": Int(port)])
        }
        switch listens.listen(port: port, app: app) {
        case let .refused(error, message):
            return BridgeControl.reply(["op": "listen", "error": error, "message": message, "port": Int(port)])
        case .listening(changed: false):
            return BridgeControl.reply(["op": "listen", "ok": "listening", "port": Int(port)])
        case .listening(changed: true):
            let rc = setListenPorts(listens.listened)
            NearbyLog.line("bridge listen \(port) (\(app.isEmpty ? "unnamed app" : app)) rc \(rc)")
            guard rc == 0 else {
                listens.unlisten(port: port, app: app)
                return BridgeControl.reply(["op": "listen", "error": "not_connected", "message": "the node is not running", "port": Int(port)])
            }
            return BridgeControl.reply(["op": "listen", "ok": "listening", "port": Int(port)])
        }
    }

    /// The ports apps listen on now (tests).
    func listenedPorts() -> [UInt16] { queue.sync { listens.listened } }

    /// On `queue`: close every held port the gate now refuses (its app's
    /// socket is gone, or a server on every address appeared).
    private func recheckListens() {
        guard let listenGate, fd >= 0, !listens.listened.isEmpty else { return }
        let dropped = listens.listened.compactMap { p -> (UInt16, String)? in listenGate(p).map { (p, $0) } }
        guard !dropped.isEmpty else { return }
        for (p, why) in dropped {
            if let holder = listens.holders[p] { listens.unlisten(port: p, app: holder) }
            NearbyLog.line("bridge closed \(p): \(why)")
        }
        let rc = setListenPorts(listens.listened)
        NearbyLog.line("bridge listens now \(listens.listened) rc \(rc)")
    }

    /// Run a recheck now (tests).
    func recheckNow() { queue.sync { recheckListens() } }

    /// On `queue`.
    private func dial(npub: String, address: String?, radio: Bool, from: sockaddr_in) {
            // Limiter first, engine never: own npub comes from the cache.
            let verdict = radio ? radioLimiter.check(npub: npub, own: cachedOwnNpub, now: Date())
                                : limiter.check(npub: npub, own: cachedOwnNpub, now: Date())
            guard verdict == .ok, let address else {
                send(BridgeControl.reply(["op": "dial", "npub": npub, "rc": -2, "why": "\(verdict)"]), to: from); return
            }
            guard backlog < Self.maxBacklog else {
                send(BridgeControl.reply(["op": "dial", "npub": npub, "rc": -2, "why": "busy"]), to: from); return
            }
            backlog += 1
            engineQueue.async { [self] in
                let rc = radio ? engine.connectRadio(npub: npub, address: address)
                               : engine.connectBridge(npub: npub, address: address)
                NearbyLog.line("bridge dial \(npub.prefix(12))… at \(address) rc \(rc)")
                queue.async { [self] in
                    backlog -= 1
                    send(BridgeControl.reply(["op": "dial", "npub": npub, "rc": Int(rc)]), to: from)
                }
            }
    }

    private var cachedOwnNpub: String?

    /// On `queue`: one refresh at a time, on the engine queue.
    private func refreshInfo() {
        engineQueue.async { [self] in
            let npub = engine.ownNpub()        // statusJSON only: never blocks
            var o: [String: Any] = ["op": "node", "running": npub != nil]
            if let npub {
                o["npub"] = npub
                if let p = engine.udpPort() { o["udp"] = Int(p) }
                if let p = engine.radioPort() { o["radio"] = Int(p) }
            }
            let reply = BridgeControl.reply(o)
            queue.async { [self] in
                cache.store(reply, now: Date())
                cachedOwnNpub = npub
                let w = waiters; waiters = []
                w.forEach { send(reply, to: $0) }
            }
        }
    }

    /// On `queue`.
    private func answer(_ req: BridgeControl.Request, from snap: BridgeSnapshot, to: sockaddr_in) {
        switch req {
        case .status: send(snap.statusReply(), to: to)
        case let .resolve(npub): send(snap.resolveReply(npub: npub), to: to)
        default: break
        }
    }

    /// On `queue`: one snapshot read at a time, on the engine queue.
    private func refreshSnapshot() {
        engineQueue.async { [self] in
            let snap = readSnapshot()
            queue.async { [self] in
                snapshot = snap
                snapshotCache.store(snap.statusReply(), now: Date())
                let w = snapshotWaiters; snapshotWaiters = []
                w.forEach { answer($0.req, from: snap, to: $0.to) }
            }
        }
    }

    /// On `queue`.
    private func send(_ d: Data, to: sockaddr_in) {
        guard fd >= 0 else { return }
        var to = to
        _ = d.withUnsafeBytes { b in
            withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, b.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
        }
    }
}

/// `<npub>.fips` names and mesh addresses (pure, tested). A mesh address is
/// `fd` + the first 15 bytes of SHA-256(x-only key), the same as upstream's
/// `FipsAddress::from_node_addr(NodeAddr::from_pubkey(..))`, so it needs no
/// engine call. Only the node can *route* to it, which is what `registered`
/// in a resolve reply is about.
public enum MeshName {
    /// The npub in `npub1….fips`, `npub1….fips.` or a bare `npub1…`, with a
    /// valid bech32 checksum and a 32-byte key; nil for anything else.
    public static func npub(of name: String) -> String? {
        var n = name.lowercased()
        if n.hasSuffix(".") { n.removeLast() }
        if n.hasSuffix(".fips") { n.removeLast(5) }
        return key(npub: n) == nil ? nil : n
    }

    /// The 32-byte x-only key in an npub, checksum verified (BIP-173 bech32).
    public static func key(npub: String) -> Data? {
        guard NearbyAdvert.isNpub(npub) else { return nil }
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        var values: [UInt8] = []
        for c in npub.dropFirst(5) {
            guard let i = charset.firstIndex(of: c) else { return nil }
            values.append(UInt8(i))
        }
        let hrp = Array("npub".utf8)
        guard polymod(hrp.map { $0 >> 5 } + [0] + hrp.map { $0 & 31 } + values) == 1 else { return nil }
        var acc = 0, bits = 0
        var out = Data()
        for v in values.dropLast(6) {
            acc = (acc << 5) | Int(v); bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8((acc >> bits) & 0xff)) }
        }
        guard out.count == 32, acc & ((1 << bits) - 1) == 0 else { return nil }
        return out
    }

    /// The mesh address (`fd…`, RFC 5952 text) of an npub, or nil.
    public static func address(npub: String) -> String? {
        guard let k = key(npub: npub) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = 0xfd
        bytes[1...] = Array(SHA256.hash(data: k).prefix(15))[...]
        var a = in6_addr()
        withUnsafeMutableBytes(of: &a) { $0.copyBytes(from: bytes) }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count)) != nil else { return nil }
        return String(cString: buf)
    }

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        let g: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        var chk: UInt32 = 1
        for v in values {
            let b = chk >> 25
            chk = ((chk & 0x1ffffff) << 5) ^ UInt32(v)
            for i in 0..<5 where (b >> i) & 1 == 1 { chk ^= g[i] }
        }
        return chk
    }
}

/// The node as the client contract sees it: its status JSON and its peers,
/// read together at most once a second (pure, tested).
struct BridgeSnapshot: Equatable {
    var running: Bool
    var npub: String?
    /// The status JSON's fields a client may read (`address`, `mtu`, …).
    var fields: [String: AnyHashable]
    /// show_peers rows, trimmed to `peerKeys`.
    var peers: [[String: AnyHashable]]
    var readError: String?

    static let statusKeys = ["npub", "address", "mtu", "dns_server", "uptime_s"]
    /// fips-android's status peer fields that the iOS engine has.
    static let peerKeys = ["npub", "node_addr", "display_name", "connectivity", "last_seen_ms", "authenticated_at_ms", "srtt_ms", "transport", "transport_addr"]
    /// macOS caps a loopback UDP datagram at net.inet.udp.maxdgram (9216).
    static let maxReply = 8192

    static let stopped = BridgeSnapshot(running: false, npub: nil, fields: [:], peers: [], readError: nil)

    static func make(status: Data?, peers: (rc: Int32, text: String)?) -> BridgeSnapshot {
        guard let status, let o = (try? JSONSerialization.jsonObject(with: status)) as? [String: Any],
              o["running"] as? Bool == true, let npub = o["npub"] as? String, NearbyAdvert.isNpub(npub) else { return .stopped }
        var fields: [String: AnyHashable] = [:]
        for k in statusKeys { if let v = o[k] as? AnyHashable, v is String || v is NSNumber { fields[k] = v } }
        var rows: [[String: AnyHashable]] = []
        var err: String?
        if let peers, peers.rc == 0,
           let p = (try? JSONSerialization.jsonObject(with: Data(peers.text.utf8))) as? [String: Any],
           let list = p["peers"] as? [[String: Any]] {
            for r in list {
                guard let n = r["npub"] as? String, NearbyAdvert.isNpub(n) else { continue }
                var row: [String: AnyHashable] = [:]
                for k in peerKeys { if let v = r[k] as? AnyHashable, v is String || v is NSNumber { row[k] = v } }
                rows.append(row)
            }
        } else {
            err = peers.map { "show_peers rc \($0.rc)" } ?? "show_peers not asked"
        }
        return BridgeSnapshot(running: true, npub: npub, fields: fields, peers: rows, readError: err)
    }

    /// Whether the node holds `npub`'s key now: itself, or a direct peer
    /// (the key came with the Noise handshake).
    func knows(_ npub: String) -> Bool { npub == self.npub || peers.contains { $0["npub"] as? String == npub } }

    func statusReply() -> Data {
        var o: [String: Any] = ["op": "status", "ok": "status", "running": running]
        guard running else { return BridgeControl.reply(o) }
        fields.forEach { o[$0.key] = $0.value }
        if let readError { o["read_error"] = readError }
        o["peers_total"] = peers.count
        var keep = peers
        while true {
            o["peers"] = keep
            let d = BridgeControl.reply(o)
            if d.count <= Self.maxReply || keep.isEmpty { return d }
            keep.removeLast(max(1, keep.count / 4))
        }
    }

    func resolveReply(npub: String) -> Data {
        guard let addr = MeshName.address(npub: npub) else { return BridgeControl.badName() }
        return BridgeControl.reply(["op": "resolve", "ok": "resolved", "npub": npub, "name": "\(npub).fips",
                                    "addr": addr, "registered": running && knows(npub)])
    }
}

extension BridgeControl {
    /// fips-android's error shape (`share.rs` `Response::Error`).
    static func badName() -> Data {
        reply(["op": "resolve", "error": "invalid_input", "message": "not a <npub>.fips name"])
    }
}

/// A tiny client for the contract, for an app on the same phone (NV): one
/// request, one reply, over UDP to 127.0.0.1:4240. Blocking; call it off the
/// main thread. No reply within `timeout` means FIPS Node isn't running (or
/// its tunnel is off): fall back to your own path.
public struct BridgeClient {
    public struct Status: Decodable, Equatable {
        public var running: Bool
        public var npub: String?
        public var address: String?
        public var mtu: Int?
        public var dns_server: String?
        public var uptime_s: UInt64?
        public var peers_total: Int?
        public var peers: [Peer]?
        public struct Peer: Decodable, Equatable {
            public var npub: String
            public var node_addr: String?
            public var display_name: String?
            public var connectivity: String?
        }
    }

    public struct Resolved: Decodable, Equatable {
        public var npub: String
        public var addr: String
        /// The node holds this key now (itself or a direct peer), so the
        /// first packet finds a route. When false, look `<npub>.fips` up
        /// through the system resolver first: the tunnel's DNS teaches the node.
        public var registered: Bool
    }

    public enum Failure: Error, Equatable { case noReply, badName, badReply }

    public var port: UInt16
    public var timeout: TimeInterval
    /// Optional: the name (or bundle id) FIPS Node lists this app under on
    /// its Home, "Apps using this node". Sent as `"app"` with every request.
    public var app: String?

    public init(port: UInt16 = BridgeControl.port, timeout: TimeInterval = 1, app: String? = nil) {
        self.port = port
        self.timeout = timeout
        self.app = app
    }

    public func status() throws -> Status {
        try JSONDecoder().decode(Status.self, from: ask(#"{"v":1,"op":"status"}"#))
    }

    /// `name` is `<npub>.fips` or a bare npub.
    public func resolve(_ name: String) throws -> Resolved {
        guard let npub = MeshName.npub(of: name) else { throw Failure.badName }
        let d = try ask(#"{"v":1,"op":"resolve","npub":"\#(npub)"}"#)
        if let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], o["error"] != nil { throw Failure.badName }
        guard let r = try? JSONDecoder().decode(Resolved.self, from: d) else { throw Failure.badReply }
        return r
    }

    /// Open `port` (1024-16383) to new flows from any mesh node; this app
    /// decides who it serves. Name the app (`app`): only the same name can
    /// unlisten. Listen again after FIPS Node's tunnel restarts.
    public func listen(_ port: UInt16) throws {
        try expect(ask(#"{"v":1,"op":"listen","port":\#(port)}"#), ok: "listening")
    }

    public func unlisten(_ port: UInt16) throws {
        try expect(ask(#"{"v":1,"op":"unlisten","port":\#(port)}"#), ok: "unlistened")
    }

    /// Why a listen was refused: Android's error kind (`permission_denied`,
    /// `addr_in_use`, `out_of_memory`, `not_connected`, `invalid_input`).
    public struct Refused: Error, Equatable {
        public var error: String
        public var message: String
    }

    private func expect(_ d: Data, ok: String) throws {
        guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { throw Failure.badReply }
        if let e = o["error"] as? String { throw Refused(error: e, message: o["message"] as? String ?? "") }
        guard o["ok"] as? String == ok else { throw Failure.badReply }
    }

    /// `text` with this client's `"app"` added, the name cut to
    /// `BridgeAppLog.maxName` so the request stays under 512 bytes (Tron).
    func named(_ text: String) -> String {
        var text = text
        if let app, text.hasSuffix("}"),
           let quoted = try? JSONSerialization.data(withJSONObject: String(app.prefix(BridgeAppLog.maxName)),
                                                     options: .fragmentsAllowed) {
            text = String(text.dropLast()) + #","app":"# + String(decoding: quoted, as: UTF8.self) + "}"
        }
        return text
    }

    func ask(_ text: String) throws -> Data {
        let text = named(text)
        let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { throw Failure.noReply }
        defer { close(s) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var to = NearbyRelay.loopback(port: port)
        let out = Array(text.utf8)
        let sent = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(s, out, out.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        } }
        guard sent == out.count else { throw Failure.noReply }
        var buf = [UInt8](repeating: 0, count: 9216)
        let n = recv(s, &buf, buf.count, 0)
        guard n > 0 else { throw Failure.noReply }
        return Data(buf[0..<n])
    }
}
