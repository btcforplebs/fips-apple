import XCTest
import Yams
import FipsNodeSettings
import FipsNodeNearby

/// "mac should act like phone does" (Tod 12-12, Logen FIPS-MAIN f14d9814):
/// config v4 moves every Mac config to the iPhone's defaults (Nostr on,
/// configured_only, the two public nodes), the rules are the iPhone's, and
/// the Ways page has the LAN switch.
@MainActor
final class MacLikePhoneTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "MacLikePhoneTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    private let ok: (String) -> Bool = { _ in true }
    /// The Mac TF app's mesh npub (memory: npub1ecat…hcuf).
    private let npub = "npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf"

    private func node(_ yaml: String) throws -> Yams.Node { try XCTUnwrap(try Yams.compose(yaml: yaml)) }

    private func assertPhoneDefaults(_ y: String, port: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertNil(MacConfigRules.problem(y), file: file, line: line)
        XCTAssertEqual(MacConfigRules.udpPort(y), port, "the fixed port kept", file: file, line: line)
        let nostr = try node(y)["node"]?["rendezvous"]?["nostr"]
        XCTAssertEqual(nostr?["enabled"]?.bool, true, file: file, line: line)
        XCTAssertEqual(nostr?["advertise"]?.bool, false, file: file, line: line)
        XCTAssertEqual(nostr?["policy"]?.string, "configured_only", file: file, line: line)
        XCTAssertEqual(nostr?["share_local_candidates"]?.bool, false, file: file, line: line)
        XCTAssertTrue((nostr?["advert_relays"]?.sequence.map(Array.init) ?? []).contains { $0.string == PublicBootstrap.advertRelay },
                      file: file, line: line)
        XCTAssertNil(try node(y)["node"]?["leaf_only"], "still a full node", file: file, line: line)
        let picks = PublicBootstrap.pick(ownNpub: npub).map(\.npub)
        let peers = ConfigStore(yaml: y).peers
        for p in picks {
            let e = peers.first { $0.npub == p }
            XCTAssertNotNil(e, file: file, line: line)
            XCTAssertEqual(e?.viaNostr, true, "dialed from its advert", file: file, line: line)
        }
        XCTAssertTrue(Set(InboundPeers.npubs(y)).isDisjoint(with: picks), "public nodes may not open flows to the Mac",
                      file: file, line: line)
    }

    func testTheStarterIsTheIPhonesWithAFixedPortAndAFullNode() throws {
        let y = MacConfigUpgrade.starter(port: 41234, npub: npub)
        try assertPhoneDefaults(y, port: 41234)
        let peers = ConfigStore(yaml: y).peers
        XCTAssertEqual(peers.map(\.npub), PublicBootstrap.pick(ownNpub: npub).map(\.npub), "the picks only (v5)")
        XCTAssertFalse(y.contains("162.243.8.222"), "no droplet")
        // The same picks as the iPhone's starter for the same npub.
        XCTAssertTrue(y.hasSuffix(PublicBootstrap.peersYAML(ownNpub: npub)))
        XCTAssertTrue(NodeConfigText.iPhoneStarterPicks(npub).allSatisfy { y.contains($0) })
    }

    func testAnUneditedV3StarterBecomesTheStarter() {
        let d = defaults()
        d.set(3, forKey: MacDNSUpgrade.versionKey)
        let v3 = MacConfigUpgrade.v3(port: 50123)
        XCTAssertEqual(MacConfigUpgrade.apply(v3, d, npub: npub, valid: ok), MacConfigUpgrade.starter(port: 50123, npub: npub))
        XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), MacConfigUpgrade.version)
        XCTAssertEqual(MacConfigUpgrade.apply(v3, d, npub: npub, valid: ok), v3, "once only")
    }

    /// v5 (Logen FIPS-MAIN c17e4af6): the v4 starter without the droplet.
    func testTheV5StarterIsV4WithoutTheDroplet() {
        XCTAssertEqual(MacConfigUpgrade.starter(port: 41234, npub: npub),
                       MacConfigUpgrade.starterV4(port: 41234, npub: npub).replacingOccurrences(of: MacConfigUpgrade.dropletYAML, with: ""))
        XCTAssertTrue(MacConfigUpgrade.starterV4(port: 41234, npub: npub).contains(MacConfigUpgrade.dropletYAML))
    }

    /// An unedited v4 starter (or the peerless base) moves to v5; the same
    /// v4 starter edited keeps its peers, droplet included.
    func testAnUneditedV4StarterLosesTheDropletAnEditedOneKeepsIt() {
        for old in [MacConfigUpgrade.starterV4(port: 41234, npub: npub), MacConfigUpgrade.base(port: 41234)] {
            let d = defaults()
            d.set(4, forKey: MacDNSUpgrade.versionKey)
            XCTAssertEqual(MacConfigUpgrade.apply(old, d, npub: npub, valid: ok), MacConfigUpgrade.starter(port: 41234, npub: npub))
            XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), 5)
        }
        let d = defaults()
        d.set(4, forKey: MacDNSUpgrade.versionKey)
        let edited = MacConfigUpgrade.starterV4(port: 41234, npub: npub) + "# mine\n"
        XCTAssertEqual(MacConfigUpgrade.apply(edited, d, npub: npub, valid: ok), edited, "edited: left alone")
        XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), 5)
    }

    /// A fresh Mac with the Keychain locked: the peerless base at 3, the
    /// picks on the first launch with the npub.
    func testNoNpubFreshBaseThenThePicks() {
        let d = defaults()
        d.set(3, forKey: MacDNSUpgrade.versionKey)
        let b = MacConfigUpgrade.base(port: 50123)
        XCTAssertTrue(ConfigStore(yaml: b).peers.isEmpty)
        XCTAssertNil(MacConfigRules.problem(b))
        XCTAssertEqual(MacConfigUpgrade.apply(b, d, npub: nil, valid: ok), b)
        XCTAssertEqual(MacConfigUpgrade.apply(b, d, npub: npub, valid: ok), MacConfigUpgrade.starter(port: 50123, npub: npub))
    }

    func testNoNpubWaitsAtV3() {
        let d = defaults()
        d.set(3, forKey: MacDNSUpgrade.versionKey)
        let v3 = MacConfigUpgrade.v3(port: 50123)
        XCTAssertEqual(MacConfigUpgrade.apply(v3, d, npub: nil, valid: ok), v3)
        XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), 3, "tries again next launch")
        // An old v2 Mac with no key yet gets the peerless base now (v5: no droplet).
        let d2 = defaults()
        d2.set(2, forKey: MacDNSUpgrade.versionKey)
        XCTAssertEqual(MacConfigUpgrade.apply(MacConfigUpgrade.v2(port: 50123), d2, npub: nil, valid: ok),
                       MacConfigUpgrade.base(port: 50123))
        XCTAssertEqual(d2.integer(forKey: MacDNSUpgrade.versionKey), 3)
    }

    func testAV2StarterGoesAllTheWayInOneLaunch() throws {
        let d = defaults()
        d.set(2, forKey: MacDNSUpgrade.versionKey)
        let out = MacConfigUpgrade.apply(MacConfigUpgrade.v2(port: 41234), d, npub: npub, valid: ok)
        XCTAssertEqual(out, MacConfigUpgrade.starter(port: 41234, npub: npub))
    }

    /// Existing Mac configs move to the iPhone's defaults (Tod): peers kept,
    /// Nostr on, the picks added once.
    func testAnEditedConfigMovesToThePhoneDefaultsAndKeepsItsPeers() throws {
        let d = defaults()
        d.set(3, forKey: MacDNSUpgrade.versionKey)
        let mine = """
            node:
              heartbeat_interval_secs: 7
              rendezvous:
                nostr:
                  enabled: false
                  advertise: false
                  policy: configured_only
                  share_local_candidates: false
                  advert_relays: ["wss://relay.primal.net"]
                  dm_relays: ["wss://relay.primal.net"]
            dns:
              enabled: true
            transports:
              udp:
                bind_addr: "0.0.0.0:41234"
                advertise_on_nostr: false
                public: false
            peers:
              - npub: "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73"
                alias: "droplet"
                addresses:
                  - transport: udp
                    addr: "162.243.8.222:2121"
              - npub: "npub1qurswpc8qurswpc8qurswpc8qurswpc8qurswpc8qurswpc8qursnvjvl7"
                alias: "phone"

            """
        let out = MacConfigUpgrade.apply(mine, d, npub: npub, valid: ok)
        try assertPhoneDefaults(out, port: 41234)
        let root = try node(out)
        XCTAssertEqual(root["node"]?["heartbeat_interval_secs"]?.int, 7, "the user's own value kept")
        let peers = ConfigStore(yaml: out).peers
        XCTAssertEqual(Array(peers.prefix(2)).map(\.alias), ["droplet", "phone"], "own peers first, in order")
        XCTAssertEqual(peers.count, 4)
        XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), MacConfigUpgrade.version)
        // A pick already listed is not added twice.
        let again = MacConfigUpgrade.phoneDefaults(out, npub: npub)
        XCTAssertEqual(ConfigStore(yaml: again).peers.count, 4)
    }

    func testAnEngineRefusalKeepsTheSavedConfig() {
        let d = defaults()
        d.set(3, forKey: MacDNSUpgrade.versionKey)
        let mine = MacConfigUpgrade.v3(port: 41234) + "# mine\n"
        XCTAssertEqual(MacConfigUpgrade.apply(mine, d, npub: npub, valid: { _ in false }), mine)
        XCTAssertEqual(d.integer(forKey: MacDNSUpgrade.versionKey), MacConfigUpgrade.version, "not retried every launch")
    }

    func testRulesAreThePhones() {
        let base = MacConfigUpgrade.starter(port: 41234, npub: npub)
        XCTAssertNil(MacConfigRules.problem(base))
        XCTAssertNil(MacConfigRules.problem(MacConfigUpgrade.v3(port: 41234)), "Nostr off still allowed")
        func with(_ a: String, _ b: String) -> String {
            XCTAssertTrue(base.contains(a), a)
            return base.replacingOccurrences(of: a, with: b)
        }
        XCTAssertNotNil(MacConfigRules.problem(with("policy: configured_only", "policy: open")))
        XCTAssertNotNil(MacConfigRules.problem(with("      policy: configured_only\n", "")), "upstream default is open")
        XCTAssertNotNil(MacConfigRules.problem(with("advertise: false\n      policy", "advertise: true\n      policy")))
        XCTAssertNotNil(MacConfigRules.problem(with("      advertise: false\n      policy", "      policy")), "upstream default advertises")
        XCTAssertNotNil(MacConfigRules.problem(with("share_local_candidates: false", "share_local_candidates: true")))
        XCTAssertNotNil(MacConfigRules.problem(with("advertise_on_nostr: false", "advertise_on_nostr: true")))
        XCTAssertNotNil(MacConfigRules.problem(with("\"wss://relay.primal.net\", \"wss://relay.btcforplebs.com\", \"wss://offchain.pub\"",
                                                    "\"wss://relay.damus.io\"")))
        XCTAssertNotNil(MacConfigRules.problem(with("bind_addr: \"0.0.0.0:41234\"", "bind_addr: \"0.0.0.0:0\"")), "fixed port")
    }

    func testWaysWords() {
        XCTAssertTrue(WaysWords.footer.contains("this Mac"))
        XCTAssertFalse(WaysWords.footer.contains("phone"))
        XCTAssertTrue(NearbyService.lanEnabled(defaults()), "LAN on by default, as on the iPhone")
    }
}

/// The iPhone starter's public peer lines for `npub` (PublicBootstrap is shared).
enum NodeConfigText {
    static func iPhoneStarterPicks(_ npub: String) -> [String] {
        PublicBootstrap.pick(ownNpub: npub).map { "npub: \"\($0.npub)\"" }
    }
}
