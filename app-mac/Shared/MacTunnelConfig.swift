import Foundation

/// What the Mac app puts in the VPN profile for its tunnel: the node YAML and,
/// as on iOS, who may open flows to this Mac (`InboundPeers`, shared from
/// app/App: its peers minus the public nodes the apps ship; the app side is
/// in App/MacTunnelProvider.swift). The tunnel writes the list in as
/// `inbound_from:` (`InboundYAML`); none means nobody.
enum MacTunnelConfig {
    /// The YAML the tunnel starts the node with.
    static func startYAML(_ conf: [String: Any]) -> String {
        InboundYAML.inject(conf[FipsNodeShared.yamlKey] as? String ?? "",
                           npubs: conf[FipsNodeShared.inboundKey] as? [String] ?? [])
    }
}
