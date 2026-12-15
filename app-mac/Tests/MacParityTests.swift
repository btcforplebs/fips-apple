import XCTest
import Yams
import FipsNodeSettings
import FipsNodeNearby

/// Mac catch-up with the iPhone's build 9 (Tod 12-12, Logen 3a63e4dc):
/// config v3 (link timers, droplet for an unedited starter), Home's apps.
@MainActor
final class MacParityTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "MacParityTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    private let ok: (String) -> Bool = { _ in true }

    private func node(_ yaml: String) throws -> Yams.Node {
        try XCTUnwrap(try Yams.compose(yaml: yaml))
    }

    func testTheStarterKeepsTheMacRulesAndDialsTheDropletDirectly() throws {
        let y = MacConfigUpgrade.v3(port: 41234)
        XCTAssertNil(MacConfigRules.problem(y), "Nostr off, fixed port, nothing advertised")
        XCTAssertEqual(MacConfigRules.udpPort(y), 41234)
        let peers = ConfigStore(yaml: y).peers
        XCTAssertEqual(peers.map(\.npub), [PublicNodes.middle?.npub].compactMap { $0 })
        XCTAssertEqual(peers.first?.addresses.map(\.addr), ["162.243.8.222:2121"])
        XCTAssertEqual(peers.first?.viaNostr, false, "dialed directly, nothing on relays")
        XCTAssertTrue(InboundPeers.npubs(y).isEmpty, "the droplet may not open flows to the Mac")
        let root = try node(y)
        XCTAssertEqual(root["node"]?["rendezvous"]?["nostr"]?["enabled"]?.bool, false)
        XCTAssertNil(root["node"]?["leaf_only"], "still a full node")
        for (path, value) in PhoneTimers.values {
            var n: Yams.Node? = root["node"]
            for k in path { n = n?[k] }
            XCTAssertEqual(n?.int, value, path.joined(separator: "."))
        }
    }

    /// v5: with no npub yet, an unedited v2 goes to the peerless base (no
    /// droplet), not to v3.
    func testAnUneditedV2StarterBecomesTheBaseOnTheSamePort() {
        let d = defaults()
        d.set(2, forKey: MacDNSUpgrade.versionKey)
        let v2 = MacConfigUpgrade.v2(port: 50123)
        XCTAssertEqual(MacConfigUpgrade.apply(v2, d, valid: ok), MacConfigUpgrade.base(port: 50123))
        XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), 3)
        XCTAssertEqual(MacConfigUpgrade.apply(v2, d, valid: ok), v2, "once only")
    }

    /// Tron L1: a Mac first set up before e9e93b5 (v1 starter) still counts
    /// as unedited after MacDNSUpgrade rewrote it through Yams.
    func testAnUneditedV1StarterIsStillAStarter() {
        let d = defaults()
        let v1 = MacConfigUpgrade.v1(port: 41234)
        let dnsOn = MacDNSUpgrade.apply(v1, d)
        XCTAssertNotEqual(dnsOn, MacConfigUpgrade.v2(port: 41234), "Yams rewrote it")
        XCTAssertEqual(MacConfigUpgrade.apply(dnsOn, d, valid: ok), MacConfigUpgrade.base(port: 41234))
        // Really edited (a peer of its own): no droplet.
        let edited = MacDNSUpgrade.dnsOn(v1.replacingOccurrences(of: "peers: []",
            with: "peers:\n  - npub: \"npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf\""))
        let d2 = defaults()
        d2.set(2, forKey: MacDNSUpgrade.versionKey)
        XCTAssertEqual(ConfigStore(yaml: MacConfigUpgrade.apply(edited, d2, valid: ok)).peers.count, 1)
    }

    func testAnEditedConfigGetsTheTimersButKeepsItsPeers() throws {
        let d = defaults()
        d.set(2, forKey: MacDNSUpgrade.versionKey)
        let mine = """
            node:
              heartbeat_interval_secs: 7
              rendezvous:
                nostr:
                  enabled: false
            dns:
              enabled: true
            transports:
              udp:
                bind_addr: "0.0.0.0:41234"
            peers:
              - npub: "npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf"
                alias: "phone"

            """
        let out = MacConfigUpgrade.apply(mine, d, valid: ok)
        let root = try node(out)
        XCTAssertEqual(root["node"]?["heartbeat_interval_secs"]?.int, 7, "the user's own value kept")
        XCTAssertEqual(root["node"]?["link_dead_timeout_secs"]?.int, 12)
        XCTAssertEqual(root["node"]?["retry"]?["max_backoff_secs"]?.int, 30)
        XCTAssertEqual(root["node"]?["session"]?["idle_timeout_secs"]?.int, 900)
        XCTAssertEqual(ConfigStore(yaml: out).peers.map(\.alias), ["phone"], "no droplet added to an edited config")
        XCTAssertNil(MacConfigRules.problem(out))
    }

    func testAnEngineRefusalKeepsTheSavedConfig() {
        let d = defaults()
        d.set(2, forKey: MacDNSUpgrade.versionKey)
        let mine = MacConfigUpgrade.v2(port: 41234) + "# mine\n"
        XCTAssertEqual(MacConfigUpgrade.apply(mine, d, valid: { _ in false }), mine)
        XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), 3, "not retried every launch")
    }

    func testAFirstStarterGetsDnsThenTimers() throws {
        let d = defaults()
        let first = """
            node:
              rendezvous:
                nostr:
                  enabled: false
            dns:
              enabled: false
            transports:
              udp:
                bind_addr: "0.0.0.0:41234"
            peers: []

            """
        let out = MacConfigUpgrade.apply(MacDNSUpgrade.apply(first, d), d, valid: ok)
        let root = try node(out)
        XCTAssertEqual(root["dns"]?["enabled"]?.bool, true)
        XCTAssertEqual(root["node"]?["link_dead_timeout_secs"]?.int, 12)
        XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), 3)
    }

    func testHomeAppsBook() {
        let raw = Data(#"{"apps":[{"name":"Nostr Vault","first_seen":1,"last_seen":2}]}"#.utf8)
        XCTAssertEqual(BridgeAppBook.parse(raw)?.map(\.name), ["Nostr Vault"])
        XCTAssertEqual(BridgeAppBook.command, "show_bridge_apps")
    }
}
