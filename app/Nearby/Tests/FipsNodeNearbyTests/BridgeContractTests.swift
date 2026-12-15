import XCTest
import Darwin
@testable import FipsNodeNearby

private let own = "npub1k7skrx8xskz5q2ja0fuj6u2putv9pgavgcdh5f8pm00vw5z3asss82vvqj"
private let peer = "npub129jz88e633z2f3wm07xh0y40sjvsspwmyvswg6w7j4pn0s9yqhcsem8sx7"
/// The secp256k1 generator's x as an npub: upstream's identity test pins its
/// address, computed outside the crate (fips-core identity/tests.rs).
private let generator = "npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d"

/// The client contract: `status` and `resolve` (docs/BRIDGE_CONTRACT.md).
final class MeshNameTests: XCTestCase {
    func testAddressMatchesUpstreamVector() {
        XCTAssertEqual(MeshName.address(npub: generator), "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2")
        XCTAssertEqual(MeshName.key(npub: generator)?.map { String(format: "%02x", $0) }.joined(),
                       "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
    }

    func testNames() {
        XCTAssertEqual(MeshName.npub(of: "\(peer).fips"), peer)
        XCTAssertEqual(MeshName.npub(of: "\(peer).fips."), peer)
        XCTAssertEqual(MeshName.npub(of: "\(peer.uppercased()).FIPS"), peer, "DNS names are case-insensitive")
        XCTAssertEqual(MeshName.npub(of: peer), peer)
        XCTAssertNil(MeshName.npub(of: "example.com"))
        XCTAssertNil(MeshName.npub(of: "\(peer).fips.example.com"))
        XCTAssertNil(MeshName.npub(of: "sub.\(peer).fips"))
        XCTAssertNil(MeshName.npub(of: ""))
    }

    func testChecksumIsChecked() {
        // Shape-valid (isNpub) but one character off: a typo must not resolve to someone's address.
        var typo = Array(peer); typo[20] = typo[20] == "q" ? "p" : "q"
        XCTAssertTrue(NearbyAdvert.isNpub(String(typo)))
        XCTAssertNil(MeshName.key(npub: String(typo)))
        XCTAssertNil(MeshName.address(npub: String(typo)))
        XCTAssertNil(MeshName.key(npub: "nsec1" + peer.dropFirst(5)))
    }

    func testParse() {
        func j(_ s: String) -> Data { Data(s.utf8) }
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"status"}"#)), .status)
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"resolve","name":"\#(peer).fips"}"#)), .resolve(npub: peer))
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"resolve","npub":"\#(peer)"}"#)), .resolve(npub: peer), "Android's shape")
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"resolve","name":"example.com"}"#)), .badName)
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"resolve"}"#)), .badName)
        XCTAssertNil(BridgeControl.parse(j(#"{"v":2,"op":"status"}"#)))
        XCTAssertNil(BridgeControl.parse(j(#"{"op":"resolve","npub":"\#(peer)"}"#)), "no version, no answer")
    }
}

final class BridgeSnapshotTests: XCTestCase {
    let status = Data(#"{"running":true,"npub":"\#(own)","address":"fd62:cb13:cbed:7cd5:417:c36a:9156:d19e","mtu":1280,"dns_server":"fd00::53","uptime_s":93,"packets_to_mesh":4}"#.utf8)
    let peers = (rc: Int32(0), text: #"{"peers":[{"npub":"\#(peer)","node_addr":"17a8","display_name":"pad","connectivity":"direct","link_id":7,"bytes_sent":9}]}"#)

    func obj(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }

    func testStatusReply() {
        let o = obj(BridgeSnapshot.make(status: status, peers: peers).statusReply())
        XCTAssertEqual(o["v"] as? Int, 1)
        XCTAssertEqual(o["ok"] as? String, "status")
        XCTAssertEqual(o["running"] as? Bool, true)
        XCTAssertEqual(o["npub"] as? String, own)
        XCTAssertEqual(o["address"] as? String, "fd62:cb13:cbed:7cd5:417:c36a:9156:d19e")
        XCTAssertEqual(o["mtu"] as? Int, 1280)
        XCTAssertEqual(o["dns_server"] as? String, "fd00::53")
        XCTAssertNil(o["packets_to_mesh"], "only the documented fields")
        let rows = o["peers"] as? [[String: Any]]
        XCTAssertEqual(rows?.count, 1)
        XCTAssertEqual(rows?.first?["npub"] as? String, peer)
        XCTAssertEqual(rows?.first?["connectivity"] as? String, "direct")
        XCTAssertNil(rows?.first?["bytes_sent"])
        XCTAssertNil(o["read_error"])
    }

    func testOwnAddressIsTheComputedOne() {
        // The status JSON's address (from the engine) and MeshName agree on the same key.
        XCTAssertEqual(MeshName.address(npub: own), "fd62:cb13:cbed:7cd5:417:c36a:9156:d19e")
    }

    func testStoppedNode() {
        let o = obj(BridgeSnapshot.make(status: Data(#"{"running":false}"#.utf8), peers: nil).statusReply())
        XCTAssertEqual(o["running"] as? Bool, false)
        XCTAssertNil(o["npub"]); XCTAssertNil(o["peers"])
        XCTAssertEqual(BridgeSnapshot.make(status: nil, peers: nil), .stopped)
        let r = obj(BridgeSnapshot.stopped.resolveReply(npub: peer))
        XCTAssertEqual(r["addr"] as? String, MeshName.address(npub: peer), "the address needs no node")
        XCTAssertEqual(r["registered"] as? Bool, false)
    }

    func testPeersReadFailureIsSaidNotHidden() {
        let o = obj(BridgeSnapshot.make(status: status, peers: (rc: -3, text: "")).statusReply())
        XCTAssertEqual(o["running"] as? Bool, true)
        XCTAssertEqual(o["read_error"] as? String, "show_peers rc -3", "no peer feed is not the same as no peers")
    }

    func testResolveReply() {
        let snap = BridgeSnapshot.make(status: status, peers: peers)
        let r = obj(snap.resolveReply(npub: peer))
        XCTAssertEqual(r["ok"] as? String, "resolved")
        XCTAssertEqual(r["addr"] as? String, "fd17:a8f6:ef95:c1a9:b9e3:76b:bd43:44ff")
        XCTAssertEqual(r["name"] as? String, "\(peer).fips")
        XCTAssertEqual(r["registered"] as? Bool, true, "a direct peer: its key came with the handshake")
        XCTAssertEqual(obj(snap.resolveReply(npub: own))["registered"] as? Bool, true)
        let g = obj(snap.resolveReply(npub: generator))
        XCTAssertEqual(g["addr"] as? String, "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2")
        XCTAssertEqual(g["registered"] as? Bool, false)
    }

    /// A busy node must still fit one loopback datagram (macOS maxdgram 9216).
    func testManyPeersFitOneDatagram() {
        let row = #"{"npub":"\#(peer)","node_addr":"17a8f6ef95c1a9b9e3076bbd4344ff00","display_name":"\#(String(repeating: "x", count: 60))","connectivity":"direct"}"#
        let many = (rc: Int32(0), text: #"{"peers":[\#(Array(repeating: row, count: 200).joined(separator: ","))]}"#)
        let d = BridgeSnapshot.make(status: status, peers: many).statusReply()
        XCTAssertLessThanOrEqual(d.count, BridgeSnapshot.maxReply)
        let o = obj(d)
        XCTAssertEqual(o["peers_total"] as? Int, 200)
        XCTAssertGreaterThan((o["peers"] as? [Any])?.count ?? 0, 10)
    }
}

/// The real socket service on a spare port, with the shipped client.
final class BridgeContractServiceTests: XCTestCase {
    final class Calls: @unchecked Sendable {
        var statusReads = 0; var showPeers = 0; var connects = 0
        let lock = NSLock()
    }

    func makeService(port: UInt16, calls: Calls, running: Bool = true, contractOnly: Bool = false) -> BridgeControlService {
        let node = NearbyNode(
            statusJSON: {
                calls.lock.withLock { calls.statusReads += 1 }
                return Data((running ? #"{"running":true,"npub":"\#(own)","address":"fd62:cb13:cbed:7cd5:417:c36a:9156:d19e","mtu":1280,"uptime_s":5}"# : #"{"running":false}"#).utf8)
            },
            control: { cmd, _, _ in
                switch cmd {
                case "show_peers":
                    calls.lock.withLock { calls.showPeers += 1 }
                    return (0, #"{"peers":[{"npub":"\#(peer)","connectivity":"direct"}]}"#)
                case "show_transports": return (0, #"{"transports":[{"type":"udp","local_addr":"0.0.0.0:61234"}]}"#)
                case "connect": calls.lock.withLock { calls.connects += 1 }; return (0, "{}")
                default: return (-1, "")
                }
            })
        return BridgeControlService(node: node, port: port, contractOnly: contractOnly)
    }

    /// The Mac tunnel's bridge: status and resolve answer, and nothing on
    /// the Mac can make its node dial (hello, dial and linked get no reply).
    func testContractOnlyAnswersStatusAndResolveAndNothingElse() throws {
        let calls = Calls()
        let svc = makeService(port: 44249, calls: calls, contractOnly: true)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let client = BridgeClient(port: 44249, timeout: 0.5)

        XCTAssertEqual(try client.status().npub, own)
        XCTAssertEqual(try client.resolve(generator).addr, "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2")
        XCTAssertThrowsError(try client.resolve("example.com")) { XCTAssertEqual($0 as? BridgeClient.Failure, .badName) }
        for ask in [#"{"v":1,"op":"hello"}"#,
                    #"{"v":1,"op":"dial","npub":"\#(peer)","port":42407}"#,
                    #"{"v":1,"op":"dial","lane":"radio","npub":"\#(peer)","port":42407}"#,
                    #"{"v":1,"op":"linked","npub":"\#(peer)","port":42407}"#] {
            XCTAssertThrowsError(try client.ask(ask), ask) { XCTAssertEqual($0 as? BridgeClient.Failure, .noReply) }
        }
        calls.lock.withLock { XCTAssertEqual(calls.connects, 0, "never dials") }
    }

    func testClientStatusAndResolve() throws {
        let calls = Calls()
        let svc = makeService(port: 44244, calls: calls)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let client = BridgeClient(port: 44244, timeout: 2)

        let st = try client.status()
        XCTAssertTrue(st.running)
        XCTAssertEqual(st.npub, own)
        XCTAssertEqual(st.address, "fd62:cb13:cbed:7cd5:417:c36a:9156:d19e")
        XCTAssertEqual(st.mtu, 1280)
        XCTAssertEqual(st.peers?.map(\.npub), [peer])

        let r = try client.resolve("\(peer).fips")
        XCTAssertEqual(r, BridgeClient.Resolved(npub: peer, addr: "fd17:a8f6:ef95:c1a9:b9e3:76b:bd43:44ff", registered: true))
        let g = try client.resolve(generator)
        XCTAssertEqual(g.addr, "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2")
        XCTAssertFalse(g.registered)
        XCTAssertThrowsError(try client.resolve("example.com")) { XCTAssertEqual($0 as? BridgeClient.Failure, .badName) }

        // hello still works beside the contract.
        XCTAssertEqual((try? JSONSerialization.jsonObject(with: client.ask(#"{"v":1,"op":"hello"}"#))).flatMap { $0 as? [String: Any] }?["npub"] as? String, own)
    }

    func testServerSaysBadName() throws {
        let svc = makeService(port: 44245, calls: Calls())
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let d = try BridgeClient(port: 44245, timeout: 2).ask(#"{"v":1,"op":"resolve","name":"npub1nope.fips"}"#)
        let o = try XCTUnwrap((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])
        XCTAssertEqual(o["error"] as? String, "invalid_input")
    }

    func testStoppedNodeAnswersNotRunning() throws {
        let svc = makeService(port: 44246, calls: Calls(), running: false)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let st = try BridgeClient(port: 44246, timeout: 2).status()
        XCTAssertFalse(st.running)
        XCTAssertNil(st.npub)
    }

    func testNoNodeMeansNoReply() {
        XCTAssertThrowsError(try BridgeClient(port: 44247, timeout: 0.3).status()) {
            XCTAssertEqual($0 as? BridgeClient.Failure, .noReply)
        }
    }

    /// Same rule as hello (Tron M1): a status/resolve flood reads the node at
    /// most once a second.
    func testFloodReadsTheNodeAtMostOnceASecond() throws {
        let calls = Calls()
        let svc = makeService(port: 44248, calls: calls)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let s = socket(AF_INET, SOCK_DGRAM, 0); defer { close(s) }
        var to = NearbyRelay.loopback(port: 44248)
        for i in 0..<2000 {
            let d = Array((i % 2 == 0 ? #"{"v":1,"op":"status"}"# : #"{"v":1,"op":"resolve","npub":"\#(peer)"}"#).utf8)
            _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.sendto(s, d, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        Thread.sleep(forTimeInterval: 1.5)
        calls.lock.withLock { XCTAssertLessThanOrEqual(calls.showPeers, 3, "one snapshot per second, not one per packet") }
    }
}
