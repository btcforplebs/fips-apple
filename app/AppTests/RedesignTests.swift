import XCTest
import FipsNodeSettings
@testable import FipsNodeApp

/// The fips-android redesign's pure parts: show_peers paths, the path rows'
/// words, Add a peer, the setup cards and the numbers.
@MainActor
final class RedesignTests: XCTestCase {
    let drop = "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73"

    private func json(_ s: String) -> Data { Data(s.utf8) }

    func testParsesEveryPathWithItsNumbers() {
        let peers = PeerPaths.parse(json(#"""
        {"peers":[{"npub":"npub1x","display_name":"Mac","connectivity":"connected","transport_type":"ble",
          "transport_addr":"[::1]:42117","mmp":{"srtt_ms":33.5},"last_seen_ms":1000,"authenticated_at_ms":500,
          "paths":[
            {"transport_type":"ble","transport":"ble","addr":"[::1]:42117","state":"live","active":true,
             "role":"backup","min_rtt_ms":33,"rtt_samples":12,"etx":1.1,"score":1.463},
            {"transport_type":"udp","transport":null,"addr":"192.168.8.2:4871","state":"dead","active":false},
            {"transport_type":"tcp","transport":"tcp","addr":"23.1.2.3:443","state":"live","active":false}
          ]}]}
        """#))
        XCTAssertEqual(peers.count, 1)
        let p = peers[0]
        XCTAssertEqual(p.npub, "npub1x")
        XCTAssertTrue(p.connected)
        XCTAssertEqual(p.srttMs, 33.5)
        XCTAssertEqual(p.lastSeenMs, 1000)
        XCTAssertEqual(p.authenticatedAtMs, 500)
        XCTAssertEqual(p.paths.map(\.lane), [.bluetooth, .lan, .tcp])
        XCTAssertEqual(p.paths[0].minRttMs, 33)
        XCTAssertEqual(p.paths[0].score, 1.463)
        XCTAssertEqual(p.paths[0].role, "backup")
        XCTAssertEqual(p.paths[1].instance, "", "a null transport name reads as empty")
        XCTAssertNil(p.paths[1].minRttMs)
        XCTAssertNil(p.paths[2].score)
    }

    func testReadsTheDataWrapperAndConnectivity() {
        let peers = PeerPaths.parse(json(#"{"data":{"peers":[{"npub":"a","connectivity":"stale"},{"npub":"b"}]}}"#))
        XCTAssertEqual(peers.map(\.connected), [false, true], "no connectivity field = linked, as Ways reads it")
        XCTAssertEqual(PeerPaths.parse(json("not json")), [])
    }

    func testPathWords() {
        func path(_ type: String, _ addr: String, state: String = "live", active: Bool = false) -> PeerPath {
            PeerPath(transportType: type, instance: "", addr: addr, state: state, active: active, role: "",
                     minRttMs: nil, etx: 0, score: nil)
        }
        XCTAssertEqual(path("udp", "127.0.0.1:53011").title, "LAN · UDP", "a Nearby relay")
        XCTAssertEqual(path("udp", "[fe80::1]:4871").title, "LAN · UDP")
        XCTAssertEqual(path("udp", "[::1]:42117").title, "Bluetooth", "the radio relay")
        XCTAssertEqual(path("udp", "162.243.8.222:2121").title, "Internet · UDP")
        XCTAssertEqual(path("tcp", "23.1.2.3:443").title, "Internet · TCP")
        XCTAssertEqual(path("udp", "1.2.3.4:1", active: true).tag?.word, "active")
        XCTAssertEqual(path("udp", "1.2.3.4:1").tag?.word, "standby")
        XCTAssertEqual(path("udp", "1.2.3.4:1", state: "dead").tag?.word, "dead")
        XCTAssertEqual(path("udp", "1.2.3.4:1", state: "dead").tag?.warn, true)
        XCTAssertEqual(path("udp", "1.2.3.4:1", state: "probing").tag?.word, "probing")
        XCTAssertNil(path("udp", "1.2.3.4:1", state: "").tag)
    }

    func testDetailShowsOnlyAnIPv4Address() {
        XCTAssertEqual(PeerPath.detail(etx: 1.1, score: 1.463, address: "162.243.8.222:2121"),
                       "etx 1.10 · score 1.46 · 162.243.8.222:2121")
        XCTAssertEqual(PeerPath.detail(etx: 0, score: nil, address: "[fe80::1]:4871"), "")
        XCTAssertEqual(PeerPath.detail(etx: 0, score: nil, address: "127.0.0.1:53011"), "", "a relay port means nothing")
        XCTAssertEqual(PeerPath.detail(etx: 1, score: nil, address: nil), "etx 1.00")
    }

    func testActivePathFirstAndOldEngineFallback() {
        let p = LinkedPeer(npub: "a", displayName: "", connected: true, transportType: "udp",
                           transportAddr: "1.2.3.4:5", srttMs: 9, lastSeenMs: 0, authenticatedAtMs: 0, paths: [
            PeerPath(transportType: "tcp", instance: "", addr: "x", state: "live", active: false, role: "", minRttMs: nil, etx: 0, score: nil),
            PeerPath(transportType: "udp", instance: "", addr: "y", state: "live", active: true, role: "", minRttMs: nil, etx: 0, score: nil),
        ])
        XCTAssertEqual(PeerPaths.shown(p).map(\.addr), ["y", "x"])
        var old = p
        old.paths = []
        XCTAssertEqual(PeerPaths.shown(old).map(\.addr), ["1.2.3.4:5"], "no paths: the one transport it named")
        XCTAssertEqual(PeerPaths.shown(old).first?.active, true)
    }

    func testBestRTTIgnoresUnlinkedPeers() {
        func lp(_ c: Bool, _ r: Double?) -> LinkedPeer {
            LinkedPeer(npub: UUID().uuidString, displayName: "", connected: c, transportType: "", transportAddr: "",
                       srttMs: r, lastSeenMs: 0, authenticatedAtMs: 0, paths: [])
        }
        XCTAssertEqual(PeerPaths.bestRTT([lp(true, 40), lp(false, 3), lp(true, 12), lp(true, nil)]), 12)
        XCTAssertNil(PeerPaths.bestRTT([lp(false, 3)]))
    }

    func testAddAPeerUsesThePeerLinkRules() throws {
        let link = try PeerAdd.link(npub: " \(drop) ", addr: "162.243.8.222:2121")
        XCTAssertEqual(link.npub, drop)
        XCTAssertEqual(link.udp, ["162.243.8.222:2121"])
        XCTAssertThrowsError(try PeerAdd.link(npub: drop, addr: "no-port"))
        XCTAssertThrowsError(try PeerAdd.link(npub: "npub1nope", addr: "1.2.3.4:5"))
        let v6 = try PeerAdd.link(npub: drop, addr: "[fd00::1]:4871")
        XCTAssertEqual(v6.udp, ["[fd00::1]:4871"])
    }

    func testSetupCardsAskOnlyWhatIsNeeded() {
        XCTAssertEqual(SetupStep.steps(lanOn: true), [.localNetwork, .vpn])
        XCTAssertEqual(SetupStep.steps(lanOn: false), [.vpn])
    }

    func testPublicPeersNameTheDropletAndBootstrapNodes() {
        XCTAssertEqual(PublicPeers.name(drop), "btcforplebs")
        XCTAssertEqual(PublicPeers.name(PublicBootstrap.recommended[0].npub), PublicBootstrap.recommended[0].name)
        XCTAssertTrue(PublicPeers.isPublic(drop.uppercased()))
        XCTAssertFalse(PublicPeers.isPublic("npub1someone"))
    }

    func testNumbers() {
        XCTAssertEqual(NodeFormat.duration(59), "59s")
        XCTAssertEqual(NodeFormat.duration(754), "12m")
        XCTAssertEqual(NodeFormat.duration(4_754), "1h 19m")
        XCTAssertEqual(NodeFormat.duration(90_000), "1d 1h")
        XCTAssertEqual(NodeFormat.ms(4.21), "4.2 ms")
        XCTAssertEqual(NodeFormat.ms(87.9), "87 ms")
        XCTAssertEqual(NodeFormat.short(drop), "npub1emh5l…grma73")
    }
}
