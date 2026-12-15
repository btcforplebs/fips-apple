import XCTest
import NetworkExtension
@testable import FipsNodeApp

/// The utun MTU is 1280 whatever the engine reports (Arjen on fips#221,
/// Tod 12-11): the node's effective IPv6 MTU can drop below 1280, and IPv6
/// forbids a link that small.
final class TunnelMTUTests: XCTestCase {
    func testEngineMTUBelow1280IsNotCopied() {
        let s = TunnelNetworkSettings.make(status: ["address": "fd62::1", "mtu": 1203], dns: true)
        XCTAssertEqual(s.mtu?.intValue, 1280)
    }

    func testEngineMTUAbove1280IsNotCopied() {
        let s = TunnelNetworkSettings.make(status: ["address": "fd62::1", "mtu": 1400], dns: true)
        XCTAssertEqual(s.mtu?.intValue, 1280)
    }

    func testRestOfSettingsUnchanged() {
        let s = TunnelNetworkSettings.make(status: ["address": "fd62::1", "mtu": 1203, "dns_server": "fd00::53"], dns: true)
        XCTAssertEqual(s.ipv6Settings?.addresses, ["fd62::1"])
        XCTAssertEqual(s.ipv6Settings?.includedRoutes?.first?.destinationAddress, "fd00::")
        XCTAssertEqual(s.dnsSettings?.servers, ["fd00::53"])
        XCTAssertEqual(s.dnsSettings?.matchDomains, ["fips"])
        XCTAssertNil(TunnelNetworkSettings.make(status: ["dns_server": "fd00::53"], dns: false).dnsSettings)
    }
}
