import XCTest
import Yams

/// `.fips` names on the Mac (P0c): the tunnel serves them, and a saved
/// config from the first starter (`dns.enabled: false`) is turned on once.
final class MacDNSTests: XCTestCase {
    private let firstStarter = """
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

    private func defaults() -> UserDefaults {
        let name = "MacDNSTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    private func dnsEnabled(_ yaml: String) -> Bool? {
        ((try? Yams.compose(yaml: yaml)) ?? nil)?["dns"]?["enabled"]?.bool
    }

    func testTheFirstStarterIsTurnedOnOnceAndOnlyOnce() {
        let d = defaults()
        let on = MacDNSUpgrade.apply(firstStarter, d)
        XCTAssertEqual(dnsEnabled(on), true)
        XCTAssertEqual(((try? Yams.compose(yaml: on)) ?? nil)?["transports"]?["udp"]?["bind_addr"]?.string, "0.0.0.0:41234",
                       "the rest of the config is kept")
        // The user turns it off again: a later launch leaves it off.
        XCTAssertEqual(dnsEnabled(MacDNSUpgrade.apply(firstStarter, d)), false)
    }

    func testOnlyAnExplicitFalseIsChanged() {
        XCTAssertEqual(MacDNSUpgrade.dnsOn("peers: []\n"), "peers: []\n", "unset means on already (rust/src/config.rs)")
        XCTAssertEqual(MacDNSUpgrade.dnsOn("dns:\n  enabled: true\n"), "dns:\n  enabled: true\n")
        XCTAssertEqual(MacDNSUpgrade.dnsOn("{{ not yaml"), "{{ not yaml")
    }

    func testTheTunnelAsksForDNSOnlyWhenTheNodeServesIt() {
        let served = TunnelNetworkSettings.make(status: ["address": "fd12::1", "dns_server": "fd00::53"], dns: true)
        XCTAssertEqual(served.dnsSettings?.servers, ["fd00::53"])
        XCTAssertEqual(served.dnsSettings?.matchDomains, ["fips"], "the fips domain only")
        XCTAssertNil(TunnelNetworkSettings.make(status: ["address": "fd12::1"], dns: true).dnsSettings,
                     "dns.enabled: false: no dns_server, no resolver")
    }
}
