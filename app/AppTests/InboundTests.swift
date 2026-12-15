import XCTest
import Yams
import FipsNode
import FipsNodeSettings
@testable import FipsNodeApp

/// Who may open flows to the phone (Tron 12-10): peers the user added, never
/// the public nodes the starter config lists.
@MainActor
final class InboundTests: XCTestCase {
    private let mac = "npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf"

    private func withMac(_ yaml: String) -> String {
        let store = ConfigStore(yaml: yaml)
        var p = Peer(npub: mac)
        p.alias = "Mac"
        p.addresses = [Peer.Address(transport: "udp", addr: "192.0.2.5:2121")]
        store.setPeers(store.peers + [p])
        return store.yaml
    }

    func testTheStarterTrustsNoOne() {
        let starter = NodeConfig.starter(npub: mac)
        XCTAssertEqual(ConfigStore(yaml: starter).peers.count, 2, "2 public nodes, or this proves nothing")
        XCTAssertEqual(InboundPeers.npubs(starter), [])
        XCTAssertEqual(InboundPeers.npubs(NodeConfig.starterYAMLv4), [], "v4: the droplet alone")
    }

    func testAPeerTheUserAddedIsTrustedAndOnlyThat() {
        let yaml = withMac(NodeConfig.starter(npub: mac))
        XCTAssertEqual(InboundPeers.npubs(yaml), [mac])
    }

    func testEveryPublicNodeIsLeftOut() {
        let store = ConfigStore(yaml: "peers: []\n")
        let all = PublicBootstrap.recommended.map(\.npub) + PublicNodes.irisSeeds.map(\.npub) + [PublicNodes.middle!.npub]
        store.setPeers(all.map { Peer(npub: $0.uppercased()) } + [Peer(npub: mac), Peer(npub: mac)])
        XCTAssertEqual(InboundPeers.npubs(store.yaml), [mac], "case-blind, once each")
    }

    func testInjectWritesTheListAndReplacesAnyThere() throws {
        let yaml = withMac(NodeConfig.starter(npub: mac))
        let out = InboundYAML.inject("inbound_from: [\"npub1old\"]\n" + yaml, npubs: [mac])
        let root = try XCTUnwrap(try Yams.compose(yaml: out))
        XCTAssertEqual(root["inbound_from"]?.sequence?.compactMap(\.string), [mac])
        XCTAssertEqual(root["peers"]?.sequence?.count, 3, "the rest is kept")
        let none = try XCTUnwrap(try Yams.compose(yaml: InboundYAML.inject("", npubs: [])))
        XCTAssertEqual(none["inbound_from"]?.sequence?.count, 0)
    }

    /// The lib takes the key out before the engine sees it.
    func testTheLibAcceptsTheInjectedConfig() {
        for yaml in [InboundYAML.inject(withMac(NodeConfig.starter(npub: mac)), npubs: [mac]),
                     InboundYAML.inject(NodeConfig.starterYAMLv4, npubs: [])] {
            var err: UnsafeMutablePointer<CChar>?
            let rc = FipsNodeValidateConfig(yaml, &err)
            let why = err.map { String(cString: $0) } ?? ""
            FipsNodeFreeString(err)
            XCTAssertEqual(rc, 0, why)
        }
    }
}
