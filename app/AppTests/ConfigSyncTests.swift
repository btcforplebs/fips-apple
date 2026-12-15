import XCTest
import FipsNode
import FipsNodeSettings
@testable import FipsNodeApp

/// A VPN profile and its tunnel, in memory.
@MainActor
final class FakeTunnel: ConfigTarget {
    /// nil: no profile saved yet.
    var profile: String?
    var running: Bool
    /// The YAML the running tunnel started with.
    var tunnelYAML: String?
    var restarts = 0

    init(profile: String?, running: Bool) {
        self.profile = profile
        self.running = running
        tunnelYAML = running ? profile : nil
    }

    func profileYAML() async -> String? { profile }
    func tunnelRunning() async -> Bool { running }
    func saveProfile(_ yaml: String) async { profile = yaml }
    func restartTunnel() async {
        restarts += 1
        tunnelYAML = profile // a fresh start reads the profile
    }
}

/// Tom (FIPS-MAIN fe0d8ab5): a starter upgrade while the tunnel ran left the
/// tunnel on the old YAML, with no public-node links until a manual restart.
@MainActor
final class ConfigSyncTests: XCTestCase {
    let me = "npub1ecatyvt2k84z3kc5w69ksa0tyxx0m9avlxwy5sxftz3rum7unw9q07hcuf"

    private func defaults(_ name: String = #function) -> UserDefaults {
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    /// The bug: a v4 tunnel is running, the app launches and upgrades the
    /// starter to v5. The running tunnel must end up on v5, public nodes and all.
    func testStarterUpgradeReachesTheRunningTunnel() async throws {
        let d = defaults()
        let v4 = NodeConfig.loadOrCreate(d, npub: nil) // Keychain locked: the peerless base
        XCTAssertEqual(v4, NodeConfig.starterBase)
        let tunnel = FakeTunnel(profile: v4, running: true)

        let v5 = NodeConfig.loadOrCreate(d, npub: me) // next launch: upgraded
        XCTAssertNotEqual(v5, v4)
        let act = await ConfigSync.apply(v5, to: tunnel)

        XCTAssertEqual(act, .saveAndRestart)
        XCTAssertEqual(tunnel.profile, v5)
        XCTAssertEqual(tunnel.restarts, 1)
        XCTAssertEqual(tunnel.tunnelYAML, v5, "the running tunnel picked up v5")
        let picks = ConfigStore(yaml: try XCTUnwrap(tunnel.tunnelYAML)).peers.filter(\.viaNostr)
        XCTAssertEqual(picks.count, 2, "the two public nodes are configured in the tunnel")
    }

    /// Any saved edit while running restarts the tunnel on it.
    func testSavedEditWhileRunningRestarts() async {
        let tunnel = FakeTunnel(profile: NodeConfig.starterYAMLv4, running: true)
        let edited = NodeConfig.starter(npub: me)
        await ConfigSync.apply(edited, to: tunnel)
        XCTAssertEqual(tunnel.tunnelYAML, edited)
        XCTAssertEqual(tunnel.restarts, 1)
    }

    /// Off: the profile is updated for the next start, nothing is started.
    func testSavedEditWhileOffOnlySavesTheProfile() async {
        let tunnel = FakeTunnel(profile: NodeConfig.starterYAMLv4, running: false)
        let edited = NodeConfig.starter(npub: me)
        let act = await ConfigSync.apply(edited, to: tunnel)
        XCTAssertEqual(act, .saveProfile)
        XCTAssertEqual(tunnel.profile, edited)
        XCTAssertEqual(tunnel.restarts, 0)
        XCTAssertNil(tunnel.tunnelYAML)
    }

    /// Same YAML (every launch with no upgrade): no save, no restart.
    func testUnchangedYAMLLeavesTheTunnelAlone() async {
        let tunnel = FakeTunnel(profile: NodeConfig.starterYAMLv4, running: true)
        let act = await ConfigSync.apply(NodeConfig.starterYAMLv4, to: tunnel)
        XCTAssertEqual(act, .none)
        XCTAssertEqual(tunnel.restarts, 0)
    }

    /// No profile yet: the first switch-on writes it, so nothing to do.
    func testNoProfileYetDoesNothing() async {
        let tunnel = FakeTunnel(profile: nil, running: false)
        let act = await ConfigSync.apply(NodeConfig.starterYAMLv4, to: tunnel)
        XCTAssertEqual(act, .none)
        XCTAssertNil(tunnel.profile)
    }
}
