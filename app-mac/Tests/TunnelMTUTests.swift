import XCTest
import NetworkExtension

/// The utun MTU is 1280 whatever the engine reports (Arjen on fips#221,
/// Tod 12-11): the node's effective IPv6 MTU can drop below 1280, and IPv6
/// forbids a link that small.
final class MacTunnelMTUTests: XCTestCase {
    func testEngineMTUBelow1280IsNotCopied() {
        let s = TunnelNetworkSettings.make(status: ["address": "fd62::1", "mtu": 1203], dns: false)
        XCTAssertEqual(s.mtu?.intValue, 1280)
    }

    func testEngineMTUAbove1280IsNotCopied() {
        let s = TunnelNetworkSettings.make(status: ["address": "fd62::1", "mtu": 1400], dns: false)
        XCTAssertEqual(s.mtu?.intValue, 1280)
    }

    func testDNSOffSetsNoResolver() {
        let s = TunnelNetworkSettings.make(status: ["address": "fd62::1", "mtu": 1203, "dns_server": "fd00::53"], dns: false)
        XCTAssertEqual(s.ipv6Settings?.addresses, ["fd62::1"])
        XCTAssertNil(s.dnsSettings)
    }
}
