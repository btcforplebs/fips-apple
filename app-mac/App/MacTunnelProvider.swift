import Foundation

extension MacTunnelConfig {
    /// The VPN profile's providerConfiguration for `yaml`.
    @MainActor static func provider(yaml: String) -> [String: Any] {
        [FipsNodeShared.yamlKey: yaml, FipsNodeShared.inboundKey: InboundPeers.npubs(yaml)]
    }
}
