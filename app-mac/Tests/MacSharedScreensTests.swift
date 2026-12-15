import XCTest
import FipsNodeSettings
import FipsNodeStatus

/// The Mac shows the iPhone's screens (Logen, FIPS-DNS 45638b32): Home,
/// Peers, Ways to connect, the setup cards and the trust sheet are built
/// from app-common. Only the words that name the device differ.
@MainActor
final class MacSharedScreensTests: XCTestCase {
    private let pad = "npub129jz88e633z2f3wm07xh0y40sjvsspwmyvswg6w7j4pn0s9yqhcsem8sx7"
    private let own = "npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf"

    func testHomeAndPeersSayMac() {
        XCTAssertEqual(HomeWords.join, "Click to join the mesh")
        XCTAssertTrue(SetupStep.vpn.body.hasPrefix("macOS asks"))
        XCTAssertFalse(PeersWords.noPeersYet.contains("iPhone"), "no Link your iPhone any more")
        XCTAssertFalse(PeersWords.publicNodes.contains("phone"))
        XCTAssertFalse(PeersWords.publicNodes.contains("starts with none"), "the Mac starts with the public nodes")
        XCTAssertEqual(LaneBlocker.localNetworkDenied.fix.hasPrefix("Click"), true)
    }

    /// No Bluetooth lane on the Mac, so the LAN alone is "LAN", never "All on".
    func testWaysHintWithoutBluetooth() {
        XCTAssertEqual(HomeWords.waysHint(lan: true, bluetooth: nil, needsAttention: false), "LAN")
        XCTAssertEqual(HomeWords.waysHint(lan: false, bluetooth: nil, needsAttention: false), "Internet only")
        XCTAssertEqual(HomeWords.waysHint(lan: true, bluetooth: nil, needsAttention: true), "LAN · needs attention")
        // The iPhone's lanes, same function.
        XCTAssertEqual(HomeWords.waysHint(lan: true, bluetooth: true, needsAttention: false), "All on")
        XCTAssertEqual(HomeWords.waysHint(lan: true, bluetooth: false, needsAttention: false), "LAN")
        XCTAssertEqual(HomeWords.waysHint(lan: false, bluetooth: true, needsAttention: false), "Bluetooth")
    }

    func testLANNoteNamesThePort() {
        XCTAssertEqual(MacWays.lanNote(port: 41234, hosts: ["192.168.1.20", "10.0.0.5"]),
                       "This Mac listens at 192.168.1.20:41234, 10.0.0.5:41234. Add it by hand on another device's Peers page if the LAN switch is off there.")
        XCTAssertTrue(MacWays.lanNote(port: nil, hosts: ["192.168.1.20"]).contains("no fixed UDP port"))
        XCTAssertTrue(MacWays.lanNote(port: 41234, hosts: []).contains("No Wi-Fi or Ethernet"))
        XCTAssertTrue(LANAddresses.isPrivate("192.168.1.20"))
        XCTAssertFalse(LANAddresses.isPrivate("8.8.8.8"))
    }

    /// fipsnode://trust on the Mac: checked against the Mac's rules, so the
    /// device lands in peers (and inbound_from) and the fixed port stays.
    func testTrustLinkKeepsTheMacRules() throws {
        let starter = MacConfigUpgrade.starter(port: 41234, npub: own)
        XCTAssertNil(MacConfigRules.problem(starter))
        let r = try TrustRequest.parse(URL(string: "fipsnode://trust?npub=\(pad)&name=iPad&from=Nostr%20Vault")!)
        guard case let .add(next) = r.plan(yaml: starter, ownNpub: own) else { return XCTFail("expected add") }
        XCTAssertNil(MacConfigRules.problem(next))
        XCTAssertEqual(MacConfigRules.udpPort(next), 41234)
        XCTAssertTrue(InboundPeers.npubs(next).contains(pad))
        XCTAssertEqual(r.plan(yaml: next, ownNpub: own), .alreadyTrusted)
        XCTAssertEqual(try TrustRequest.parse(URL(string: "fipsnode://trust?npub=\(own)")!).plan(yaml: starter, ownNpub: own), .refused(.own))
    }
}
