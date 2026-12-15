import XCTest
import Darwin
@testable import FipsNodeNearby

private let own = "npub1k7skrx8xskz5q2ja0fuj6u2putv9pgavgcdh5f8pm00vw5z3asss82vvqj"
private let peer = "npub129jz88e633z2f3wm07xh0y40sjvsspwmyvswg6w7j4pn0s9yqhcsem8sx7"

final class BridgeControlParseTests: XCTestCase {
    func j(_ s: String) -> Data { Data(s.utf8) }
    func testParse() {
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"hello"}"#)), .hello)
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"dial","npub":"\#(peer)","port":42402}"#)), .dial(npub: peer, port: 42402))
    }
    func testRefusesOutsideTheContract() {
        XCTAssertNil(BridgeControl.parse(j(#"{"v":2,"op":"hello"}"#)))
        XCTAssertNil(BridgeControl.parse(j(#"{"op":"hello"}"#)))
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"dial","npub":"\#(peer)","port":2121}"#)), "engine/other ports")
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"dial","npub":"\#(peer)","port":42900}"#)))
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"dial","npub":"nsec1abc","port":42402}"#)))
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"dial","npub":"\#(peer)"}"#)))
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"connect","npub":"\#(peer)","port":42402}"#)))
        XCTAssertNil(BridgeControl.parse(Data(repeating: 0x20, count: 600)), "oversize")
        XCTAssertNil(BridgeControl.parse(j("junk")))
    }
    func testBridgeAddressRule() {
        XCTAssertTrue(FipsNodeEngine.isBridgeRelay("127.0.0.1:42100"))
        XCTAssertTrue(FipsNodeEngine.isBridgeRelay("127.0.0.1:42899"))
        XCTAssertFalse(FipsNodeEngine.isBridgeRelay("127.0.0.1:42099"))
        XCTAssertFalse(FipsNodeEngine.isBridgeRelay("192.168.1.5:42402"))
        XCTAssertFalse(FipsNodeEngine.isBridgeRelay("127.0.0.2:42402"))
        XCTAssertFalse(FipsNodeEngine.isBridgeRelay("[::1]:42402"))
    }
}

final class BridgeLimiterTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000)
    func testRedialSpacingAndOwn() {
        var l = BridgeLimiter()
        XCTAssertEqual(l.check(npub: peer, own: own, now: t0), .ok)
        XCTAssertEqual(l.check(npub: peer, own: own, now: t0 + 1), .tooSoon)
        XCTAssertEqual(l.check(npub: peer, own: own, now: t0 + 2), .ok)
        XCTAssertEqual(l.check(npub: own, own: own, now: t0 + 3), .own)
    }
    /// Tron M2: 16 made-up npubs must not lock out a real phone for the run.
    func testFullTableFreesItself() {
        var l = BridgeLimiter()
        for i in 0..<BridgeLimiter.maxPeers { XCTAssertEqual(l.check(npub: "fake\(i)", own: own, now: t0 + Double(i) * 0.01), .ok) }
        XCTAssertEqual(l.check(npub: peer, own: own, now: t0 + 1), .full)
        XCTAssertEqual(l.check(npub: peer, own: own, now: t0 + BridgeLimiter.slotTTL - 1), .full, "slots held while fresh")
        XCTAssertEqual(l.check(npub: peer, own: own, now: t0 + BridgeLimiter.slotTTL + 0.5), .ok, "expired slots free")
        XCTAssertEqual(l.check(npub: "fake0", own: own, now: t0 + BridgeLimiter.slotTTL + 1), .ok)
    }
    /// Refused requests don't use up the per-second budget.
    func testRefusedDontCountTowardRate() {
        var l = BridgeLimiter()
        XCTAssertEqual(l.check(npub: peer, own: own, now: t0), .ok)
        for _ in 0..<500 { _ = l.check(npub: peer, own: own, now: t0 + 0.5) }      // tooSoon x500
        for _ in 0..<500 { _ = l.check(npub: own, own: own, now: t0 + 0.5) }       // own x500
        XCTAssertEqual(l.check(npub: "real", own: own, now: t0 + 0.6), .ok)
    }
    func testRateCapOnAcceptedDials() {
        var l = BridgeLimiter()
        // 16 slots, re-dialed every 2 s: well under 20/s. Force the cap with a fresh window of re-dials.
        for i in 0..<BridgeLimiter.maxPeers { _ = l.check(npub: "n\(i)", own: own, now: t0) }
        var ok = 0
        for i in 0..<BridgeLimiter.maxPeers { if l.check(npub: "n\(i)", own: own, now: t0 + 2.0) == .ok { ok += 1 } }
        XCTAssertEqual(ok, BridgeLimiter.maxPeers)
        XCTAssertEqual(l.check(npub: "n0", own: own, now: t0 + 2.1), .tooSoon)
    }
}

final class NodeInfoCacheTests: XCTestCase {
    func testOneRefreshInFlightAtMostOncePerSecond() {
        var c = NodeInfoCache()
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(c.needsRefresh(now: t0))
        XCTAssertFalse(c.needsRefresh(now: t0 + 5), "one in flight")
        c.store(Data("x".utf8), now: t0 + 0.2)
        XCTAssertFalse(c.needsRefresh(now: t0 + 0.9), "fresh")
        XCTAssertTrue(c.needsRefresh(now: t0 + 1.3))
    }
}

/// The real socket service on a spare port, over a fake node.
final class BridgeControlServiceTests: XCTestCase {
    final class Calls: @unchecked Sendable {
        var connects: [String] = []; var controls = 0; var statusReads = 0; var inFlight = 0; var maxInFlight = 0
        let lock = NSLock()
    }

    func makeService(port: UInt16, calls: Calls, slow: TimeInterval = 0) -> BridgeControlService {
        let node = NearbyNode(
            statusJSON: { calls.lock.withLock { calls.statusReads += 1 }; return Data(#"{"running":true,"npub":"\#(own)","uptime_s":5}"#.utf8) },
            control: { cmd, params, _ in
                calls.lock.withLock { calls.controls += 1; calls.inFlight += 1; calls.maxInFlight = max(calls.maxInFlight, calls.inFlight) }
                Thread.sleep(forTimeInterval: slow)
                defer { calls.lock.withLock { calls.inFlight -= 1 } }
                switch cmd {
                case "show_peers": return (0, #"{"peers":[]}"#)
                case "show_transports": return (0, #"{"transports":[{"type":"udp","local_addr":"0.0.0.0:61234"}]}"#)
                case "connect": calls.lock.withLock { calls.connects.append(params ?? "") }; return (0, "{}")
                default: return (-1, "")
                }
            })
        return BridgeControlService(node: node, port: port)
    }

    func client() -> Int32 {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        var a = NearbyRelay.loopback(port: 0)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return s
    }

    func ask(_ s: Int32, _ text: String, port: UInt16) -> [String: Any]? {
        var to = NearbyRelay.loopback(port: port)
        let d = Array(text.utf8)
        _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.sendto(s, d, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var buf = [UInt8](repeating: 0, count: 600)
        let n = Darwin.recv(s, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(buf[0..<n]))) as? [String: Any]
    }

    func testHelloThenDial() throws {
        let calls = Calls()
        let svc = makeService(port: 44240, calls: calls)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let c = client(); defer { close(c) }

        let hello = try XCTUnwrap(ask(c, #"{"v":1,"op":"hello"}"#, port: 44240))
        XCTAssertEqual(hello["npub"] as? String, own)
        XCTAssertEqual(hello["udp"] as? Int, 61234)

        let dial = try XCTUnwrap(ask(c, #"{"v":1,"op":"dial","npub":"\#(peer)","port":42407}"#, port: 44240))
        XCTAssertEqual(dial["rc"] as? Int, 0)
        XCTAssertEqual(calls.connects, [#"{"address":"127.0.0.1:42407","npub":"\#(peer)","transport":"udp"}"#])

        let again = try XCTUnwrap(ask(c, #"{"v":1,"op":"dial","npub":"\#(peer)","port":42407}"#, port: 44240))
        XCTAssertEqual(again["rc"] as? Int, -2, "too soon")
        let self_ = try XCTUnwrap(ask(c, #"{"v":1,"op":"dial","npub":"\#(own)","port":42407}"#, port: 44240))
        XCTAssertEqual(self_["why"] as? String, "own")
        XCTAssertEqual(calls.connects.count, 1)

        XCTAssertNil(ask(c, #"{"v":1,"op":"dial","npub":"\#(peer)","port":2121}"#, port: 44240), "out of range: no answer, no dial")
        XCTAssertEqual(calls.connects.count, 1)
    }

    /// Home's "Apps using this node": a hello that names its app is listed,
    /// one that doesn't is the unnamed row, junk is never listed.
    func testHelloListsTheApp() throws {
        let svc = makeService(port: 44246, calls: Calls())
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let c = client(); defer { close(c) }
        XCTAssertEqual(BridgeAppBook.parse(svc.appsJSON()), [])

        let hello = try XCTUnwrap(ask(c, #"{"v":1,"op":"hello","app":"Nostr Vault"}"#, port: 44246))
        XCTAssertEqual(hello["npub"] as? String, own, "the app field changes no answer")
        XCTAssertNotNil(ask(c, #"{"v":1,"op":"hello"}"#, port: 44246))
        XCTAssertNil(ask(c, #"{"v":9,"op":"hello","app":"junk"}"#, port: 44246))

        _ = try BridgeClient(port: 44246, timeout: 2, app: "media.loge.\"dtc\"").ask(#"{"v":1,"op":"hello"}"#)

        let apps = try XCTUnwrap(BridgeAppBook.parse(svc.appsJSON()))
        XCTAssertEqual(Set(apps.map(\.name)), ["Nostr Vault", "", "media.loge.\"dtc\""], "BridgeClient names itself, quotes escaped")
    }
}

extension BridgeControlServiceTests {
    func fire(_ s: Int32, _ text: String, port: UInt16, times: Int) {
        var to = NearbyRelay.loopback(port: port)
        let d = Array(text.utf8)
        for _ in 0..<times {
            _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.sendto(s, d, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
    }

    /// Tron M1: a hello flood against a slow engine. Before the fix 2000
    /// hellos held ~70 threads and made ~280 engine calls in 1.5 s.
    func testHelloFloodCostsAtMostOneEngineCallAtATime() throws {
        let calls = Calls()
        let svc = makeService(port: 44242, calls: calls, slow: 0.3)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let c = client(); defer { close(c) }
        fire(c, #"{"v":1,"op":"hello"}"#, port: 44242, times: 2000)
        Thread.sleep(forTimeInterval: 1.5)
        calls.lock.withLock {
            XCTAssertEqual(calls.maxInFlight, 1, "one serial engine queue")
            XCTAssertLessThanOrEqual(calls.controls, 4, "refresh at most once a second (udpPort may retry)")
        }
    }

    /// Dials to made-up npubs: no engine reads before the limiter, and no
    /// more connects than slots.
    func testDialFloodNeverReadsEngineFirst() throws {
        let calls = Calls()
        let svc = makeService(port: 44243, calls: calls)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let c = client(); defer { close(c) }
        let alphabet = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        for i in 0..<200 {
            var tail = ""
            var v = i
            for _ in 0..<58 { tail.append(alphabet[v % 32]); v = v / 32 + 7 }
            fire(c, #"{"v":1,"op":"dial","npub":"npub1\#(tail)","port":42400}"#, port: 44243, times: 1)
        }
        Thread.sleep(forTimeInterval: 1.0)
        calls.lock.withLock {
            XCTAssertLessThanOrEqual(calls.connects.count, BridgeLimiter.maxPeers)
            XCTAssertEqual(calls.controls, calls.connects.count, "no show_peers/show_transports per dial")
        }
    }
}

/// Radio lane (app/Radio): `lane: radio` dials [::1] from the `radio` instance.
final class BridgeRadioLaneTests: XCTestCase {
    func j(_ s: String) -> Data { Data(s.utf8) }

    func testParseRadioLane() {
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"dial","lane":"radio","npub":"\#(peer)","port":42402}"#)),
                       .dialRadio(npub: peer, port: 42402))
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"dial","lane":"wifi","npub":"\#(peer)","port":42402}"#)), "unknown lane")
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"dial","lane":"radio","npub":"\#(peer)","port":2121}"#)), "range applies")
    }

    func testRadioAddressRule() {
        XCTAssertEqual(BridgeControl.radioRelayAddress(42402), "[::1]:42402")
        XCTAssertNil(BridgeControl.radioRelayAddress(42900))
        XCTAssertTrue(FipsNodeEngine.isRadioRelay("[::1]:42100"))
        XCTAssertFalse(FipsNodeEngine.isRadioRelay("[::1]:2121"))
        XCTAssertFalse(FipsNodeEngine.isRadioRelay("127.0.0.1:42402"))
        XCTAssertFalse(FipsNodeEngine.isRadioRelay("[fe80::1]:42402"))
        XCTAssertFalse(FipsNodeEngine.isRadioRelay("[::1]:42402x"))
    }

    let transports = Data(#"""
    {"transports":[
      {"type":"udp","name":"radio","local_addr":"[::]:40001"},
      {"type":"udp","name":"main","local_addr":"0.0.0.0:51234"}
    ]}
    """#.utf8)

    func testMainPortNeverTheRadioInstance() {
        XCTAssertEqual(FipsNodeEngine.parseUDPPort(transports), 51234, "AWDL/bridge relays must hit the main socket")
        XCTAssertEqual(FipsNodeEngine.parseRadioPort(transports), 40001)
        XCTAssertEqual(FipsNodeEngine.parseRadioPort(Data(#"{"transports":[{"type":"udp","name":"radio","local_addr":"[::1]:7"}]}"#.utf8)), 7)
        // A radio instance [::1] can't reach (IPv4) is not one we hand out.
        let wrong = Data(#"{"transports":[{"type":"udp","name":"radio","local_addr":"0.0.0.0:40001"}]}"#.utf8)
        XCTAssertNil(FipsNodeEngine.parseRadioPort(wrong))
        XCTAssertNil(FipsNodeEngine.parseRadioPort(Data(#"{"transports":[{"type":"udp","local_addr":"0.0.0.0:5"}]}"#.utf8)))
    }

    func testRadioDialNamesTheInstance() throws {
        let p = try XCTUnwrap(FipsNodeEngine.connectParams(npub: peer, address: "[::1]:42402", transport: "udp/radio"))
        XCTAssertEqual(p, #"{"address":"[::1]:42402","npub":"\#(peer)","transport":"udp\/radio"}"#)
    }
}

/// Tron M2: the lane believes a claimed key only once the node says the npub
/// is an authenticated peer whose active link runs through that relay.
final class BridgeLinkedTests: XCTestCase {
    func j(_ s: String) -> Data { Data(s.utf8) }

    func testParseLinked() {
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"linked","npub":"\#(peer)","port":42402}"#)), .linked(npub: peer, port: 42402))
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"linked","npub":"\#(peer)","port":4240}"#)), "range applies")
        XCTAssertNil(BridgeControl.parse(j(#"{"v":1,"op":"linked","lane":"radio","npub":"\#(peer)","port":42402}"#)))
    }

    let peers = Data(#"{"peers":[{"npub":"\#(peer)","link_id":7},{"npub":"\#(own)","link_id":8}]}"#.utf8)

    func testLinkedOnlyThroughThatRelay() {
        let links = Data(#"{"links":[{"link_id":7,"remote_addr":"[::1]:42402","state":"connected"},{"link_id":8,"remote_addr":"162.243.8.222:2121","state":"connected"}]}"#.utf8)
        XCTAssertTrue(FipsNodeEngine.isLinked(npub: peer, address: "[::1]:42402", peers: peers, links: links))
        XCTAssertFalse(FipsNodeEngine.isLinked(npub: peer, address: "[::1]:42403", peers: peers, links: links), "another relay")
        XCTAssertFalse(FipsNodeEngine.isLinked(npub: own, address: "[::1]:42402", peers: peers, links: links),
                       "a peer linked over the internet is not confirmed by a BLE session claiming its key")
        let connecting = Data(#"{"links":[{"link_id":7,"remote_addr":"[::1]:42402","state":"connecting"}]}"#.utf8)
        XCTAssertFalse(FipsNodeEngine.isLinked(npub: peer, address: "[::1]:42402", peers: peers, links: connecting))
        XCTAssertFalse(FipsNodeEngine.isLinked(npub: peer, address: "[::1]:42402", peers: Data("{}".utf8), links: links))
    }
}
