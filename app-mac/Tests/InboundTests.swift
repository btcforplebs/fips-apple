import XCTest
import Yams
import FipsNodeSettings

/// The Mac tunnel trusts the same peers as iOS (Tod 12-10, after bb23c21):
/// ones the user added, never the public nodes.
@MainActor
final class MacInboundTests: XCTestCase {
    private let phone = "npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf"

    private func yaml(peers: [String]) -> String {
        "peers:\n" + peers.map { "  - npub: \"\($0)\"\n    addresses:\n      - transport: udp\n        addr: \"192.0.2.5:2121\"\n" }.joined()
    }

    func testTheProfileCarriesOnlyUserAddedPeers() {
        let droplet = PublicNodes.middle!.npub
        let conf = MacTunnelConfig.provider(yaml: yaml(peers: [droplet, PublicBootstrap.recommended[0].npub, phone]))
        XCTAssertEqual(conf[FipsNodeShared.inboundKey] as? [String], [phone])
        XCTAssertNotNil(conf[FipsNodeShared.yamlKey] as? String)
        XCTAssertEqual(MacTunnelConfig.provider(yaml: "peers: []\n")[FipsNodeShared.inboundKey] as? [String], [],
                       "the Mac starter has no peers: nobody")
    }

    func testTheTunnelWritesTheListIn() throws {
        let conf = MacTunnelConfig.provider(yaml: yaml(peers: [phone]))
        let root = try XCTUnwrap(try Yams.compose(yaml: MacTunnelConfig.startYAML(conf)))
        XCTAssertEqual(root["inbound_from"]?.sequence?.compactMap(\.string), [phone])
        XCTAssertEqual(root["peers"]?.sequence?.count, 1)
    }

    func testAProfileWithoutAListTrustsNobody() throws {
        let root = try XCTUnwrap(try Yams.compose(yaml: MacTunnelConfig.startYAML([FipsNodeShared.yamlKey: yaml(peers: [phone])])))
        XCTAssertEqual(root["inbound_from"]?.sequence?.count, 0)
    }
}
