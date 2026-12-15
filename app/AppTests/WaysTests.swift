import XCTest
import FipsNodeStatus
import FipsNodeSettings
@testable import FipsNodeApp

/// Ways to connect: which way each show_peers row came in on, and the line
/// each row shows.
@MainActor
final class WaysTests: XCTestCase {
    let drop = "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73"
    let pub = Set(PublicBootstrap.recommended.map(\.npub))
    let pubOne = PublicBootstrap.recommended[1].npub

    private func peer(_ ta: String?, npub: String? = "npub1someone", type: String? = "udp",
                      c: String? = "connected", rtt: Double? = nil, tx: UInt64 = 0, rx: UInt64 = 0) -> FipsNodeStatus.Peer {
        var p = FipsNodeStatus.Peer(nodeAddr: UUID().uuidString, npub: npub, connectivity: c, transportAddr: ta,
                                    transportType: type, stats: TrafficStats(bytesSent: tx, bytesRecv: rx))
        if let rtt { p.mmp = SessionQuality(srttMs: rtt) }
        return p
    }

    private func way(_ p: FipsNodeStatus.Peer) -> Way? { Ways.classify(p, droplet: drop, publicNpubs: pub) }

    func testLocalLanesGoByAddress() {
        XCTAssertEqual(way(peer("[::1]:42117")), .bluetooth, "a radio relay")
        XCTAssertEqual(way(peer("aa:bb", type: "ble")), .bluetooth)
        XCTAssertEqual(way(peer("127.0.0.1:53011")), .lan, "a Nearby relay")
        XCTAssertNil(way(peer("127.0.0.1:42150")), "a bridge app's relay is none of these")
        XCTAssertEqual(way(peer("192.168.1.42:4871")), .lan)
        XCTAssertEqual(way(peer("10.0.0.7:4871")), .lan)
        XCTAssertEqual(way(peer("172.20.10.2:4871")), .lan, "an iPhone hotspot")
        XCTAssertEqual(way(peer("[fe80::1%en0]:4871")), .lan)
        XCTAssertEqual(way(peer("[fd12::1]:4871")), .lan)
        XCTAssertEqual(way(peer("[::1]:42117", npub: drop)), .bluetooth, "the lane decides, not who it is")
    }

    func testInternetPeersGoByNpub() {
        XCTAssertEqual(way(peer("162.243.8.222:2121", npub: drop)), .droplet)
        XCTAssertEqual(way(peer("23.182.128.74:2121", npub: pubOne)), .publicNodes)
        XCTAssertEqual(way(peer("203.0.113.9:2121")), .manual)
        XCTAssertEqual(way(peer("[2001:db8::1]:2121")), .manual, "global IPv6 is not local")
        XCTAssertEqual(way(peer("172.32.0.1:2121")), .manual, "outside 172.16/12")
        XCTAssertEqual(way(peer("fd.example.com:2121")), .manual, "a name starting fd is not ULA")
        XCTAssertEqual(way(peer(nil, npub: nil)), .manual)
    }

    func testStatsAddUpPerWay() {
        let s = Ways.stats([
            peer("162.243.8.222:2121", npub: drop, rtt: 87, tx: 100, rx: 200),
            peer("23.182.128.74:2121", npub: pubOne, rtt: 88, tx: 1, rx: 2),
            peer("203.0.113.9:2121", npub: PublicBootstrap.recommended[6].npub, c: "stale", rtt: 20, tx: 3, rx: 4),
            peer("192.168.1.42:4871", rtt: 4.2),
        ], droplet: drop, publicNpubs: pub)
        XCTAssertEqual(s[.droplet], WayStats(peers: 1, linked: 1, bytesSent: 100, bytesRecv: 200, bestRTTms: 87))
        XCTAssertEqual(s[.publicNodes]?.peers, 2)
        XCTAssertEqual(s[.publicNodes]?.linked, 1, "a stale link is not up")
        XCTAssertEqual(s[.publicNodes]?.bestRTTms, 88, "a stale link's RTT doesn't count")
        XCTAssertEqual(s[.publicNodes]?.bytesSent, 4)
        XCTAssertEqual(s[.lan]?.linked, 1)
        XCTAssertNil(s[.bluetooth])
    }

    func testLines() {
        XCTAssertEqual(Ways.line(.lan, on: false, nodeRunning: true, stats: nil, configured: nil), Way.lan.hint)
        XCTAssertEqual(Ways.line(.lan, on: true, nodeRunning: false, stats: nil, configured: nil), "On. Turn the node on to use it.")
        XCTAssertEqual(Ways.line(.lan, on: true, nodeRunning: true, stats: nil, configured: nil), "On, looking…")
        XCTAssertEqual(Ways.line(.publicNodes, on: true, nodeRunning: true, stats: nil, configured: 2), "Dialing…")
        XCTAssertEqual(Ways.line(.manual, on: true, nodeRunning: true, stats: nil, configured: 0), "None added yet.")
        XCTAssertEqual(Ways.line(.publicNodes, on: true, nodeRunning: true, stats: nil, configured: 0), "Not in your config.")
        let s = WayStats(peers: 2, linked: 1, bytesSent: 1024, bytesRecv: 2048, bestRTTms: 4.2)
        XCTAssertEqual(Ways.line(.lan, on: true, nodeRunning: true, stats: s, configured: nil), "1 linked of 2 · 4.2 ms · ↑ 1 KB  ↓ 2 KB")
        XCTAssertEqual(Ways.line(.droplet, on: true, nodeRunning: true,
                                 stats: WayStats(peers: 1, linked: 1, bestRTTms: 87), configured: 1), "1 linked · 87 ms")
    }

    func testConfiguredCountsFromTheStarter() {
        let me = "npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf"
        XCTAssertEqual(Ways.configured(NodeConfig.starter(npub: me), droplet: drop, publicNpubs: pub), [.publicNodes: 2])
        XCTAssertEqual(Ways.configured(NodeConfig.starterV6(npub: me), droplet: drop, publicNpubs: pub), [.droplet: 1, .publicNodes: 2])
        XCTAssertEqual(Ways.configured(NodeConfig.starterYAMLv3, droplet: drop, publicNpubs: pub), [:])
    }

    /// The droplet is no longer a default peer (v7): its row shows only for a
    /// config that still lists it.
    func testTheDropletRowOnlyWhenConfigured() {
        XCTAssertEqual(Ways.internet(configured: [.publicNodes: 2]), [.publicNodes, .manual])
        XCTAssertEqual(Ways.internet(configured: [.droplet: 1, .publicNodes: 2]), [.publicNodes, .droplet, .manual])
    }
}
