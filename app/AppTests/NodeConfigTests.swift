import XCTest
import Yams
import FipsNode
import FipsNodeSettings
@testable import FipsNodeApp

/// Zero setup: a fresh install dials two join.fips.network nodes (v7, no
/// droplet); an unedited starter moves to that, an edited config keeps its peers.
@MainActor
final class NodeConfigTests: XCTestCase {
    private func defaults(_ name: String = #function) -> UserDefaults {
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func peers(_ yaml: String) -> [Peer] { ConfigStore(yaml: yaml).peers }

    let me = "npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf"

    let dropletAddr = "162.243.8.222"

    /// Without the npub (Keychain locked on first launch): the peerless v7
    /// base, no droplet; the next launch with the npub adds the public nodes.
    func testFreshInstallWithoutAnNpubWritesThePeerlessBase() throws {
        let d = defaults()
        let yaml = NodeConfig.loadOrCreate(d, npub: nil)
        XCTAssertEqual(yaml, NodeConfig.starterBase)
        XCTAssertEqual(d.string(forKey: NodeConfig.defaultsKey), yaml)
        XCTAssertTrue(peers(yaml).isEmpty)
        XCTAssertFalse(yaml.contains(dropletAddr), "the droplet is no longer a default peer")
        try assertTimers(yaml)

        XCTAssertEqual(NodeConfig.loadOrCreate(d, npub: me), NodeConfig.starter(npub: me), "next launch: the picks")
        XCTAssertEqual(d.integer(forKey: NodeConfig.versionKey), NodeConfig.version)
    }

    /// v7 (Logen FIPS-MAIN c17e4af6): this phone's two join.fips.network
    /// nodes via their Nostr adverts on offchain.pub, nothing advertised, and
    /// no droplet.
    func testFreshInstallDialsTwoRecommendedNodesAndNoDroplet() throws {
        let d = defaults()
        let yaml = NodeConfig.loadOrCreate(d, npub: me)
        XCTAssertEqual(yaml, NodeConfig.starter(npub: me))
        XCTAssertEqual(d.integer(forKey: NodeConfig.versionKey), 7)
        let p = peers(yaml)
        XCTAssertEqual(p.map(\.npub), PublicBootstrap.pick(ownNpub: me).map(\.npub), "the picks, nothing else")
        XCTAssertFalse(p.contains { $0.npub == PublicNodes.middle?.npub }, "no droplet")
        XCTAssertFalse(yaml.contains(dropletAddr))
        XCTAssertEqual(p.map(\.alias), ["FIPS test-us02 (join.fips.network)", "FIPS test-us04 (join.fips.network)"])
        for pk in p {
            XCTAssertEqual(pk.viaNostr, true, "addresses come from the advert")
            XCTAssertTrue(pk.addresses.isEmpty)
        }
        let root = try XCTUnwrap(try Yams.compose(yaml: yaml))
        let nostr = root["node"]?["rendezvous"]?["nostr"]
        XCTAssertEqual(nostr?["enabled"]?.bool, true)
        XCTAssertEqual(nostr?["advertise"]?.bool, false)
        XCTAssertEqual(nostr?["policy"]?.string, "configured_only")
        let relays = nostr?["advert_relays"]?.sequence?.compactMap(\.string)
        XCTAssertEqual(relays, ["wss://relay.primal.net", "wss://relay.btcforplebs.com", "wss://offchain.pub"])
        XCTAssertEqual(nostr?["dm_relays"]?.sequence?.count, 2, "dm relays unchanged")
        XCTAssertNil(root["transports"]?["tcp"], "UDP only: an advert's TCP endpoint is never used")
        try assertTimers(yaml)
    }

    /// v7 is v6 with the droplet taken out, nothing else.
    func testTheV7StarterIsV6WithoutTheDroplet() {
        XCTAssertEqual(NodeConfig.starter(npub: me),
                       NodeConfig.starterV6(npub: me).replacingOccurrences(of: NodeConfig.dropletPeerYAML, with: ""))
        XCTAssertTrue(NodeConfig.starterV6(npub: me).contains(NodeConfig.dropletPeerYAML), "or this proves nothing")
    }

    /// Every starter the app wrote and nobody edited moves to v7; the same
    /// starter with one edit keeps its peers, droplet included.
    func testUneditedStartersMoveToV7EditedOnesKeepTheirPeers() throws {
        let olds: [(String, Int)] = [(NodeConfig.starterYAMLv4, 4), (NodeConfig.starterV5(npub: me), 5),
                                     (NodeConfig.starterV6(npub: me), 6), (NodeConfig.starterBase, 7)]
        for (old, v) in olds {
            let d = defaults("unedited\(v)")
            d.set(old, forKey: NodeConfig.defaultsKey)
            d.set(v, forKey: NodeConfig.versionKey)
            XCTAssertEqual(NodeConfig.loadOrCreate(d, npub: me), NodeConfig.starter(npub: me), "v\(v)")
            XCTAssertEqual(d.string(forKey: NodeConfig.defaultsKey), NodeConfig.starter(npub: me), "v\(v) saved")
            XCTAssertEqual(d.integer(forKey: NodeConfig.versionKey), NodeConfig.version)
            XCTAssertEqual(NodeConfig.loadOrCreate(d, npub: me), NodeConfig.starter(npub: me), "v\(v) stable")

            let e = defaults("edited\(v)")
            let edited = old + "# mine\n"
            e.set(edited, forKey: NodeConfig.defaultsKey)
            e.set(v, forKey: NodeConfig.versionKey)
            let kept = NodeConfig.loadOrCreate(e, npub: me)
            XCTAssertEqual(peers(kept), peers(edited), "v\(v) edited: peers kept")
            XCTAssertEqual(e.integer(forKey: NodeConfig.versionKey), NodeConfig.version)
        }
        let e = defaults("editedV6")
        e.set(NodeConfig.starterV6(npub: me) + "# mine\n", forKey: NodeConfig.defaultsKey)
        e.set(6, forKey: NodeConfig.versionKey)
        XCTAssertTrue(NodeConfig.loadOrCreate(e, npub: me).contains(dropletAddr), "an edited config keeps the droplet")
    }

    /// Without the npub every starter is left as it is (a v4 keeps the
    /// droplet rather than go peerless, Tron L2; a v5/v6 can't be recognised)
    /// and moves to v7 on the first launch that has the npub (Tron L1).
    func testWithoutAnNpubTheUpgradeWaits() {
        for (old, v) in [(NodeConfig.starterYAMLv4, 4), (NodeConfig.starterV5(npub: me), 5)] {
            let d = defaults("wait\(v)")
            d.set(old, forKey: NodeConfig.defaultsKey)
            d.set(v, forKey: NodeConfig.versionKey)
            XCTAssertEqual(NodeConfig.loadOrCreate(d, npub: nil), old, "v\(v): left as is")
            XCTAssertEqual(d.string(forKey: NodeConfig.defaultsKey), old)
            XCTAssertEqual(d.integer(forKey: NodeConfig.versionKey), v, "v\(v): not marked done")
            XCTAssertEqual(NodeConfig.loadOrCreate(d, npub: me), NodeConfig.starter(npub: me), "v\(v): then v7")
        }

        let e = defaults("v6NoNpub")
        e.set(NodeConfig.starterV6(npub: me), forKey: NodeConfig.defaultsKey)
        e.set(6, forKey: NodeConfig.versionKey)
        XCTAssertEqual(NodeConfig.loadOrCreate(e, npub: nil), NodeConfig.starterV6(npub: me), "left as is")
        XCTAssertEqual(e.integer(forKey: NodeConfig.versionKey), 6, "not marked done")
        XCTAssertEqual(NodeConfig.loadOrCreate(e, npub: me), NodeConfig.starter(npub: me), "next launch: v7")
        XCTAssertEqual(e.integer(forKey: NodeConfig.versionKey), 7)
    }

    // ---- v6: phone timers (net-switch fix 2) ----

    private func node(_ yaml: String) throws -> Node {
        try XCTUnwrap(try XCTUnwrap(try Yams.compose(yaml: yaml))["node"])
    }

    private func assertTimers(_ yaml: String, idle: Int = 900, file: StaticString = #filePath, line: UInt = #line) throws {
        let n = try node(yaml)
        XCTAssertEqual(n["heartbeat_interval_secs"]?.int, 5, file: file, line: line)
        XCTAssertEqual(n["link_dead_timeout_secs"]?.int, 12, file: file, line: line)
        XCTAssertEqual(n["retry"]?["max_backoff_secs"]?.int, 30, file: file, line: line)
        XCTAssertEqual(n["session"]?["idle_timeout_secs"]?.int, idle, file: file, line: line)
        var err: UnsafeMutablePointer<CChar>?
        let rc = FipsNodeValidateConfig(yaml, &err)
        let why = err.map { String(cString: $0) } ?? ""
        FipsNodeFreeString(err)
        XCTAssertEqual(rc, 0, why, file: file, line: line)
    }

    func testTheStarterSetsThePhoneTimers() throws {
        try assertTimers(NodeConfig.starter(npub: me))
        try assertTimers(NodeConfig.starterV6(npub: me))
        XCTAssertEqual(peers(NodeConfig.starterV6(npub: me)), peers(NodeConfig.starterV5(npub: me)), "v6: same peers as v5")
    }

    func testPhoneTimersTurnAnUneditedV5StarterIntoV6WordForWord() {
        XCTAssertEqual(PhoneTimers.add(to: NodeConfig.starterV5(npub: me), npub: me), NodeConfig.starterV6(npub: me))
    }

    /// Logen's phone: an edited v5 with its own peer and its own idle
    /// timeout. It gains the timers it lacks and keeps everything else.
    func testAnEditedConfigGainsOnlyTheTimersItLacks() throws {
        let d = defaults()
        let edited = """
            node:
              leaf_only: true
              session:
                idle_timeout_secs: 120
            dns:
              enabled: true
            transports:
              udp:
                bind_addr: "0.0.0.0:0"
            peers:
              - npub: "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73"
                alias: "home"
                addresses:
                  - transport: udp
                    addr: "192.168.4.171:21210"
                connect_policy: auto_connect

            """
        d.set(edited, forKey: NodeConfig.defaultsKey)
        d.set(5, forKey: NodeConfig.versionKey)
        let next = NodeConfig.loadOrCreate(d, npub: me)
        try assertTimers(next, idle: 120)
        XCTAssertEqual(peers(next), peers(edited), "peers kept")
        XCTAssertEqual(peers(next).first?.addresses.map(\.addr), ["192.168.4.171:21210"])
        XCTAssertEqual(try node(next)["leaf_only"]?.bool, true)
        XCTAssertEqual(d.string(forKey: NodeConfig.defaultsKey), next, "saved")
        XCTAssertEqual(d.integer(forKey: NodeConfig.versionKey), NodeConfig.version)
        XCTAssertEqual(NodeConfig.loadOrCreate(d, npub: me), next, "once: not touched again")
    }

    func testAConfigThatCantTakeTheTimersIsKeptAsIs() {
        for odd in ["node: [1, 2]\n", "node:\n  retry: 5\n", "peers: [\n"] {
            XCTAssertEqual(PhoneTimers.add(to: odd, npub: me), odd, odd)
        }
        let d = defaults()
        d.set("peers: [\n", forKey: NodeConfig.defaultsKey)
        d.set(5, forKey: NodeConfig.versionKey)
        XCTAssertEqual(NodeConfig.loadOrCreate(d, npub: me), "peers: [\n")
    }

    /// Bit for bit fips-android's `bootstrap::pick` (vectors from its Rust at
    /// 5c5eda0, run 12-10), so a phone picks the same two on either platform.
    func testPicksMatchAndroid() {
        let vectors: [(String, [String])] = [
            ("npub10ajq0000000000000000000000000000000000000000000000000agnk", ["test-us02", "test-uk01"]),
            ("npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73", ["test-us03", "test-us01"]),
            ("npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf", ["test-us02", "test-us04"]),
            ("npub1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq", ["test-us03", "test-uk01"]),
        ]
        for (npub, want) in vectors {
            XCTAssertEqual(PublicBootstrap.pick(ownNpub: npub).map(\.name), want, npub)
        }
    }

    func testPicksAreTwoOneWithTCPAndSpread() {
        var seen = Set<String>()
        // Random-looking npubs, as real keys are (Android's test uses fresh
        // keys): FNV-1a barely moves its high bits for inputs that differ only
        // in the last character, so sequential fake npubs would not spread.
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let npub = "npub1" + String((0..<58).map { _ in charset.randomElement(using: &rng)! })
            let p = PublicBootstrap.pick(ownNpub: npub)
            XCTAssertEqual(p.count, 2)
            XCTAssertNotEqual(p[0].npub, p[1].npub)
            XCTAssertTrue(p.contains(where: \.tcp))
            XCTAssertEqual(PublicBootstrap.pick(ownNpub: npub), p)
            p.forEach { seen.insert($0.name) }
        }
        XCTAssertEqual(seen.count, PublicBootstrap.recommended.count, "phones spread over every node")
        XCTAssertEqual(Set(PublicBootstrap.recommended.map(\.npub)).count, 7)
    }

    func testStarterKeepsThePhoneRules() async throws {
        for yaml in [NodeConfig.starterYAMLv4, NodeConfig.starterYAMLv3, NodeConfig.starterBase, NodeConfig.starter(npub: me)] {
            XCTAssertNil(ConfigRules.problem(yaml, helpRoute: false))
            let root = try XCTUnwrap(try Yams.compose(yaml: yaml))
            let nostr = root["node"]?["rendezvous"]?["nostr"]
            XCTAssertEqual(nostr?["advertise"]?.bool, false, "never advertises")
            XCTAssertEqual(nostr?["policy"]?.string, "configured_only", "no open policy")
            XCTAssertEqual(root["transports"]?["udp"]?["public"]?.bool, false, "never public")
            XCTAssertEqual(root["transports"]?["udp"]?["advertise_on_nostr"]?.bool, false)
            XCTAssertEqual(root["transports"]?["udp"]?["bind_addr"]?.string, "0.0.0.0:0", "dials out from a random port")
            XCTAssertEqual(root["node"]?["leaf_only"]?.bool, true)
        }
        for yaml in [NodeConfig.starterYAMLv4, NodeConfig.starterBase, NodeConfig.starter(npub: me)] {
            let report = await LocalValidator().validate(yaml: yaml)
            XCTAssertTrue(report.canSave, report.issues.map(\.message).joined(separator: "; "))
        }
        // The engine itself (the same checks as start): a via_nostr peer with
        // no addresses needs nostr enabled, which the starter has.
        for yaml in [NodeConfig.starterYAMLv4, NodeConfig.starterBase, NodeConfig.starter(npub: me)] {
            var err: UnsafeMutablePointer<CChar>?
            let rc = FipsNodeValidateConfig(yaml, &err)
            let why = err.map { String(cString: $0) } ?? ""
            FipsNodeFreeString(err)
            XCTAssertEqual(rc, 0, why)
        }
    }

    func testExistingV3InstallKeepsItsPeers() throws {
        let d = defaults()
        let mine = NodeConfig.starterYAMLv3.replacingOccurrences(of: "peers: []",
            with: "peers:\n  - npub: \"npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf\"\n    alias: Mac\n    addresses:\n      - transport: udp\n        addr: \"192.168.4.20:2121\"\n")
        for saved in [NodeConfig.starterYAMLv3, mine] {
            d.set(saved, forKey: NodeConfig.defaultsKey)
            d.set(3, forKey: NodeConfig.versionKey)
            let next = NodeConfig.loadOrCreate(d, npub: me)
            XCTAssertEqual(peers(next), peers(saved), "peers kept")
            try assertTimers(next)
            XCTAssertFalse(d.string(forKey: NodeConfig.defaultsKey)!.contains("162.243.8.222"))
            XCTAssertEqual(d.integer(forKey: NodeConfig.versionKey), NodeConfig.version)
        }
    }

    func testOldStartersGetDNSButNoPeer() throws {
        let d = defaults()
        d.set(NodeConfig.starterYAMLv2, forKey: NodeConfig.defaultsKey)
        d.set(2, forKey: NodeConfig.versionKey)
        let v3 = NodeConfig.loadOrCreate(d, npub: nil)
        XCTAssertEqual(try XCTUnwrap(try Yams.compose(yaml: v3))["dns"]?["enabled"]?.bool, true, "unedited v2: dns on")
        XCTAssertTrue(peers(v3).isEmpty, "no droplet")
        try assertTimers(v3)

        let edited = NodeConfig.starterYAMLv2 + "# mine\n"
        d.set(edited, forKey: NodeConfig.defaultsKey)
        d.set(2, forKey: NodeConfig.versionKey)
        let kept = NodeConfig.loadOrCreate(d, npub: nil)
        XCTAssertEqual(try XCTUnwrap(try Yams.compose(yaml: kept))["dns"]?["enabled"]?.bool, false, "edited v2 keeps dns off")
        XCTAssertTrue(peers(kept).isEmpty)
        try assertTimers(kept)
    }

    func testAdvancedIsOneKey() {
        let d = defaults()
        d.set(true, forKey: "fipsNodeStatus.advanced")
        XCTAssertTrue(AdvancedMode.migrate(d))
        XCTAssertTrue(d.bool(forKey: AdvancedMode.key))
        XCTAssertNil(d.object(forKey: "fipsNodeStatus.advanced"))
    }
}
