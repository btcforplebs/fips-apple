import FipsNodeSettings
import Foundation

/// Who may open new flows to the phone through the node's inbound filter
/// (rust/src/filter.rs): the peers the user added, never the public nodes the
/// app ships. Those are run by others (the join.fips.network test nodes by
/// third parties), and being in the starter's `peers:` is not trust (Tron,
/// 12-10). The list travels to the tunnel beside the YAML
/// (`FipsNodeShared.inboundKey`); a tunnel given none trusts nobody.
enum InboundPeers {
    /// Every public node the app can put in a config: the droplet, the
    /// recommended join.fips.network nodes, and the iris seeds.
    static var publicNpubs: Set<String> {
        Set(PublicBootstrap.recommended.map(\.npub)
            + (PublicNodes.middle.map { [$0.npub] } ?? [])
            + PublicNodes.irisSeeds.map(\.npub))
    }

    /// The npubs in `yaml`'s `peers:` that are not public nodes, in order,
    /// lowercased, once each. Empty when the YAML has no peers or won't parse.
    @MainActor static func npubs(_ yaml: String, publicNpubs: Set<String> = InboundPeers.publicNpubs) -> [String] {
        var seen = Set<String>()
        return ConfigStore(yaml: yaml).peers
            .map { $0.npub.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && !publicNpubs.contains($0) && seen.insert($0).inserted }
    }
}
