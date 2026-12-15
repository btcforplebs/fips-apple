import Foundation
import Darwin

/// The tunnel's bridge port, 127.0.0.1:4240 (fips-apple
/// `Nearby/BridgeControl.swift`), radio lane:
///
///     app -> {"v":1,"op":"hello"}
///     node <- {"v":1,"op":"node","running":true,"npub":"<MESH npub>","udp":<port>,"radio":<port>}
///     app -> {"v":1,"op":"dial","lane":"radio","npub":"<peer npub>","port":<relay port>}
///     node <- {"v":1,"op":"dial","npub":"…","rc":0}
///
/// `radio` is the node's non-accepting UDP instance (`[::]`, mtu 1400); the
/// engine never dials an IPv4 peer (the droplet) from it. `lane: radio`
/// makes the node dial `[::1]:<port>` from that instance (`udp/radio`).
public enum NodeBridgeWire {
    public static let port: UInt16 = 4240
    /// Relay ports the node accepts (BridgeControl.relayPorts).
    public static let relayPorts: ClosedRange<UInt16> = 42100...42899

    public struct NodeInfo: Equatable, Sendable {
        public var npub: String
        public var pubkey: [UInt8]
        public var radioPort: UInt16?
    }

    /// Optional `app`: the name FIPS Node lists this app under on its Home,
    /// "Apps using this node" (e.g. "SITS", "DTC Events"). Left out when nil
    /// or empty, so the request is byte-for-byte the old one.
    public static func hello(app: String? = nil) -> Data { json(named(["v": 1, "op": "hello"], app)) }

    public static func dial(npub: String, port: UInt16, app: String? = nil) -> Data {
        json(named(["v": 1, "op": "dial", "lane": "radio", "npub": npub, "port": Int(port)], app))
    }

    /// The node's answer to hello, or nil (not running, not a node reply, a
    /// bad npub). Only the PUBLIC key is kept.
    public static func parseNode(_ d: Data) -> NodeInfo? {
        guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              o["op"] as? String == "node", o["running"] as? Bool != false,
              let n = o["npub"] as? String, let key = Npub.decode(n) else { return nil }
        let r = (o["radio"] as? NSNumber).map { $0.intValue }.flatMap { (1...65535).contains($0) ? UInt16($0) : nil }
        return NodeInfo(npub: n, pubkey: key, radioPort: r)
    }

    public static func linked(npub: String, port: UInt16, app: String? = nil) -> Data {
        json(named(["v": 1, "op": "linked", "npub": npub, "port": Int(port)], app))
    }

    /// The node keeps at most 64 characters of a name; a longer one could
    /// push the request past the bridge's 512-byte limit, so cap it here.
    static let maxApp = 64

    static func named(_ o: [String: Any], _ app: String?) -> [String: Any] {
        guard let a = app?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty else { return o }
        var o = o
        o["app"] = String(a.prefix(maxApp))
        return o
    }

    /// `up` of a linked reply for `npub` at `port`, or nil when it isn't one.
    public static func parseLinked(_ d: Data, npub: String, port: UInt16) -> Bool? {
        guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              o["op"] as? String == "linked", o["npub"] as? String == npub,
              (o["port"] as? NSNumber)?.intValue == Int(port) else { return nil }
        return o["up"] as? Bool
    }

    /// rc of a dial reply for `npub`, or nil when it isn't one.
    public static func parseDial(_ d: Data, npub: String) -> Int? {
        guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              o["op"] as? String == "dial", o["npub"] as? String == npub else { return nil }
        return (o["rc"] as? NSNumber)?.intValue
    }

    static func json(_ o: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    }
}

/// Talks to the bridge port. Blocking calls: run them off the main thread.
///
/// Any app on the phone can bind 127.0.0.1:4240 first. A squatter can only
/// hand us a wrong npub or port: the exchange then presents a key the engine
/// doesn't hold, and Noise fails. Nothing secret crosses this socket.
public final class NodeBridge: @unchecked Sendable {
    private let port: UInt16
    /// Sent as `"app"` on every request: FIPS Node's Home lists the app by it.
    private let app: String?
    private let lock = NSLock()

    public init(port: UInt16 = NodeBridgeWire.port, app: String? = nil) {
        self.port = port
        self.app = app
    }

    public func hello(timeout: TimeInterval = 2) -> NodeBridgeWire.NodeInfo? {
        request(NodeBridgeWire.hello(app: app), timeout: timeout) { NodeBridgeWire.parseNode($0) }
    }

    /// 0 when the node dialed, a negative code, or nil when nothing answered.
    public func dial(npub: String, relayPort: UInt16, timeout: TimeInterval = 11) -> Int? {
        request(NodeBridgeWire.dial(npub: npub, port: relayPort, app: app), timeout: timeout) { NodeBridgeWire.parseDial($0, npub: npub) }
    }

    /// Whether the node has `npub` as an authenticated peer over the relay
    /// at `relayPort`; nil when nothing answered (an older tunnel).
    public func linked(npub: String, relayPort: UInt16, timeout: TimeInterval = 6) -> Bool? {
        request(NodeBridgeWire.linked(npub: npub, port: relayPort, app: app), timeout: timeout) {
            NodeBridgeWire.parseLinked($0, npub: npub, port: relayPort)
        }
    }

    private func request<T>(_ msg: Data, timeout: TimeInterval, parse: (Data) -> T?) -> T? {
        lock.lock(); defer { lock.unlock() }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var to = Loopback.v4(port: port)
        let sent = msg.withUnsafeBytes { b in
            withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, b.baseAddress, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
        }
        guard sent == msg.count else { return nil }
        let end = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            let left = end.timeIntervalSinceNow
            guard left > 0 else { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(left * 1000)) > 0 else { return nil }
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { fp in
                fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            guard n > 0 else { continue }
            guard from.sin_addr.s_addr == inet_addr("127.0.0.1"), from.sin_port == port.bigEndian else { continue }
            if let v = parse(Data(buf[0..<n])) { return v }
        }
    }
}

enum Loopback {
    static func v4(port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }

    static func v6(port: UInt16) -> sockaddr_in6 {
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        a.sin6_port = port.bigEndian
        a.sin6_addr = in6addr_loopback
        return a
    }

    static func isV6Loopback(_ a: sockaddr_in6) -> Bool {
        var l = in6addr_loopback
        var x = a.sin6_addr
        return memcmp(&x, &l, MemoryLayout<in6_addr>.size) == 0
    }
}
