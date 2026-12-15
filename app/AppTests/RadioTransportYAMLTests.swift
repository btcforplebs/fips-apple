import XCTest
import Yams
import FipsNode
@testable import FipsNodeApp

/// The tunnel adds the loopback-only `radio` UDP instance for the Bluetooth
/// lane; the engine itself must accept the result.
final class RadioTransportYAMLTests: XCTestCase {
    private func engineAccepts(_ yaml: String, file: StaticString = #filePath, line: UInt = #line) {
        var err: UnsafeMutablePointer<CChar>?
        let rc = FipsNodeValidateConfig(yaml, &err)
        let msg = err.map { String(cString: $0) } ?? ""
        FipsNodeFreeString(err)
        XCTAssertEqual(rc, 0, "engine refused: \(msg)\n\(yaml)", file: file, line: line)
    }

    private func udp(_ yaml: String) -> [String: Any]? {
        let o = (try? Yams.load(yaml: yaml)) as? [String: Any]
        return (o?["transports"] as? [String: Any])?["udp"] as? [String: Any]
    }

    func testStarterGetsMainAndRadio() throws {
        let out = RadioTransportYAML.inject(NodeConfig.starterYAMLv4)
        let u = try XCTUnwrap(udp(out))
        XCTAssertEqual(Set(u.keys), ["main", "radio"])
        let main = try XCTUnwrap(u["main"] as? [String: Any])
        XCTAssertEqual(main["bind_addr"] as? String, "0.0.0.0:0", "the internet socket is unchanged")
        let radio = try XCTUnwrap(u["radio"] as? [String: Any])
        XCTAssertEqual(radio["bind_addr"] as? String, "[::]:0")
        XCTAssertEqual(radio["accept_connections"] as? Bool, false, "dual-stack on Darwin: it must never accept strangers (Tron M1)")
        XCTAssertEqual(radio["mtu"] as? Int, 1400)
        XCTAssertEqual(radio["advertise_on_nostr"] as? Bool, false)
        XCTAssertEqual(radio["public"] as? Bool, false)
        // Everything else survives: the droplet peer, rendezvous, dns.
        let o = try XCTUnwrap((try Yams.load(yaml: out)) as? [String: Any])
        let peers = try XCTUnwrap(o["peers"] as? [[String: Any]])
        XCTAssertEqual(peers.first?["npub"] as? String, "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73")
        XCTAssertEqual(((o["dns"] as? [String: Any])?["enabled"]) as? Bool, true)
        let nostr = ((o["node"] as? [String: Any])?["rendezvous"] as? [String: Any])?["nostr"] as? [String: Any]
        XCTAssertEqual(nostr?["advertise"] as? Bool, false)
        engineAccepts(out)
    }

    func testEveryStarterStaysValid() {
        for y in [NodeConfig.starterYAMLv4, NodeConfig.starterYAMLv3, NodeConfig.starterYAMLv2] {
            engineAccepts(RadioTransportYAML.inject(y))
        }
    }

    func testNamedInstancesGainRadioOnce() throws {
        let named = """
            transports:
              udp:
                lan:
                  bind_addr: "0.0.0.0:0"
                wan:
                  bind_addr: "0.0.0.0:2121"
            peers: []
            """
        let out = RadioTransportYAML.inject(named)
        XCTAssertEqual(Set(try XCTUnwrap(udp(out)).keys), ["lan", "wan", "radio"])
        XCTAssertEqual(RadioTransportYAML.inject(out), out, "a config that has radio is left alone")
        engineAccepts(out)
    }

    func testUnreadableOrNoUDPIsUnchanged() {
        XCTAssertEqual(RadioTransportYAML.inject(""), "")
        let noUDP = "peers: []\n"
        XCTAssertEqual(RadioTransportYAML.inject(noUDP), noUDP)
        XCTAssertEqual(RadioTransportYAML.inject("transports: [1, 2"), "transports: [1, 2")
    }
}
