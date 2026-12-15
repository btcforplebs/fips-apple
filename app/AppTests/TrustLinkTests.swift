import XCTest
import Yams
import FipsNodeSettings
@testable import FipsNodeApp

/// fipsnode://trust (P0a): a link only asks; Allow adds the device to
/// `peers:`, and so to `inbound_from:`. Nothing else ever adds it.
@MainActor
final class TrustLinkTests: XCTestCase {
    private let pad = "npub129jz88e633z2f3wm07xh0y40sjvsspwmyvswg6w7j4pn0s9yqhcsem8sx7"
    private let own = "npub1k7skrx8xskz5q2ja0fuj6u2putv9pgavgcdh5f8pm00vw5z3asss82vvqj"

    private func url(_ s: String) -> URL { URL(string: s)! }
    private func link(npub: String? = nil, name: String = "iPad", from: String = "Nostr%20Vault") -> URL {
        url("fipsnode://trust?npub=\(npub ?? pad)&name=\(name)&from=\(from)")
    }

    func testParse() throws {
        let r = try TrustRequest.parse(link())
        XCTAssertEqual(r, TrustRequest(npub: pad, name: "iPad", from: "Nostr Vault"))
        XCTAssertEqual(try TrustRequest.parse(url("FIPSNODE://trust?npub=\(pad.uppercased())")).npub, pad, "case-blind")
        XCTAssertEqual(try TrustRequest.parse(url("fipsnode:trust?npub=\(pad)")).npub, pad, "no slashes")
        let bare = try TrustRequest.parse(url("fipsnode://trust?npub=\(pad)"))
        XCTAssertEqual(bare.name, "Unnamed device")
        XCTAssertEqual(bare.from, "An app")
        XCTAssertEqual(try TrustRequest.parse(url("fipsnode://trust?npub=\(pad)&npub=\(own)")).npub, pad, "first value wins")
    }

    func testRefusals() {
        func refusal(_ u: URL) -> TrustRequest.Refusal? {
            do { _ = try TrustRequest.parse(u); return nil } catch { return error as? TrustRequest.Refusal }
        }
        XCTAssertEqual(refusal(url("fips:\(pad)")), .notATrustLink)
        XCTAssertEqual(refusal(url("fipsnode://open?npub=\(pad)")), .notATrustLink)
        XCTAssertEqual(refusal(url("fipsnode://trust?name=iPad")), .badNpub)
        var typo = Array(pad); typo[20] = typo[20] == "q" ? "p" : "q"
        XCTAssertEqual(refusal(link(npub: String(typo))), .badNpub, "a typo never becomes a trusted stranger")
        XCTAssertEqual(refusal(link(npub: "nsec1" + pad.dropFirst(5))), .badNpub)
        XCTAssertEqual(refusal(link(npub: "fips:\(pad)?udp=192.0.2.1:2121")), .badNpub, "not a peer link")
    }

    func testShownTextIsCleaned() {
        XCTAssertEqual(TrustRequest.clean("  i\u{202E}daP \n\t Pro "), "idaP Pro", "no direction overrides, spaces collapsed")
        XCTAssertEqual(TrustRequest.clean("a\u{0000}b\u{200B}c"), "abc")
        XCTAssertEqual(TrustRequest.clean(String(repeating: "x", count: 200)).count, TrustRequest.maxName)
        XCTAssertEqual(try TrustRequest.parse(link(name: "%E2%80%AEdaPi")).name, "daPi")
    }

    func testAllowAddsTheDeviceToPeersAndInbound() throws {
        let starter = NodeConfig.starter(npub: own)
        XCTAssertEqual(InboundPeers.npubs(starter), [], "trusts nobody first, or this proves nothing")
        let r = try TrustRequest.parse(link())
        guard case let .add(next) = r.plan(yaml: starter, ownNpub: own) else { return XCTFail("expected add") }
        XCTAssertEqual(InboundPeers.npubs(next), [pad], "inbound_from comes from peers")
        let added = try XCTUnwrap(ConfigStore(yaml: next).peers.last)
        XCTAssertEqual(added.npub, pad)
        XCTAssertEqual(added.alias, "iPad")
        XCTAssertTrue(added.viaNostr, "a bare npub is found through Nostr, as Settings > Peers > Paste does")
        XCTAssertEqual(added.connectPolicy, "auto_connect")
        XCTAssertNil(ConfigRules.problem(next))
        XCTAssertEqual(ConfigStore(yaml: next).peers.count, ConfigStore(yaml: starter).peers.count + 1, "the rest is kept")
        // The tunnel's YAML: inbound_from holds it.
        let tunnel = InboundYAML.inject(next, npubs: InboundPeers.npubs(next))
        XCTAssertEqual(((try? Yams.compose(yaml: tunnel)) ?? nil)?["inbound_from"]?.sequence?.compactMap(\.string), [pad])
    }

    func testAnExistingPeerIsLeftAlone() throws {
        let store = ConfigStore(yaml: NodeConfig.starter(npub: own))
        var p = Peer(npub: pad)
        p.alias = "Pad"
        p.addresses = [Peer.Address(transport: "udp", addr: "192.0.2.7:41234")]
        store.setPeers(store.peers + [p])
        let r = try TrustRequest.parse(link(npub: pad.uppercased(), name: "Evil"))
        XCTAssertEqual(r.plan(yaml: store.yaml, ownNpub: own), .alreadyTrusted,
                       "its addresses, name and via_nostr stay as the user set them")
    }

    func testOwnAndPublicKeysAreRefused() throws {
        let starter = NodeConfig.starter(npub: own)
        XCTAssertEqual(try TrustRequest.parse(link(npub: own)).plan(yaml: starter, ownNpub: own), .refused(.own))
        for npub in InboundPeers.publicNpubs {
            XCTAssertEqual(try TrustRequest.parse(link(npub: npub)).plan(yaml: starter, ownNpub: own), .refused(.publicNode), npub)
        }
    }

    func testTheTrustListStaysSmall() throws {
        let store = ConfigStore(yaml: NodeConfig.starter(npub: own))
        // 32 valid npubs that aren't public nodes: x-only keys 1…32.
        let keys = (1...TrustRequest.maxTrusted).map { Self.npub(byte: UInt8($0)) }
        store.setPeers(store.peers + keys.map { k in var p = Peer(npub: k); p.viaNostr = true; return p })
        XCTAssertEqual(InboundPeers.npubs(store.yaml).count, TrustRequest.maxTrusted)
        XCTAssertEqual(try TrustRequest.parse(link()).plan(yaml: store.yaml, ownNpub: own), .refused(.full))
    }

    /// An npub for the 32-byte key 00…00<b> (checksum computed here).
    static func npub(byte b: UInt8) -> String {
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        var bytes = [UInt8](repeating: 0, count: 32); bytes[31] = b
        var acc = 0, bits = 0, data: [UInt8] = []
        for x in bytes { acc = (acc << 8) | Int(x); bits += 8; while bits >= 5 { bits -= 5; data.append(UInt8((acc >> bits) & 31)) } }
        if bits > 0 { data.append(UInt8((acc << (5 - bits)) & 31)) }
        let hrp = Array("npub".utf8)
        let gen: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        func polymod(_ v: [UInt8]) -> UInt32 {
            var chk: UInt32 = 1
            for x in v { let top = chk >> 25; chk = (chk & 0x1ffffff) << 5 ^ UInt32(x); for i in 0..<5 where (top >> i) & 1 == 1 { chk ^= gen[i] } }
            return chk
        }
        let pm = polymod(hrp.map { $0 >> 5 } + [0] + hrp.map { $0 & 31 } + data + [0, 0, 0, 0, 0, 0]) ^ 1
        let check = (0..<6).map { UInt8((pm >> (5 * (5 - $0))) & 31) }
        return "npub1" + String((data + check).map { charset[Int($0)] })
    }
}
