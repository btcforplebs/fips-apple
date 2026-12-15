import Foundation

/// What the Mac app and its tunnel extension agree on.
enum FipsNodeShared {
    static let tunnelBundle = "com.havenapp.fipsnode.tunnel"
    /// Keychain access group both targets list (team prefix included), from
    /// Info.plist `FipsNodeKeyGroup` (`$(DEVELOPMENT_TEAM).…` at build time).
    /// The node key (the mesh key, never an account key) lives here; the YAML
    /// travels in the VPN profile's providerConfiguration.
    static let keyAccessGroup = Bundle.main.object(forInfoDictionaryKey: "FipsNodeKeyGroup") as? String ?? ""
    /// providerConfiguration key holding the node YAML.
    static let yamlKey = "yaml"
    /// providerConfiguration key holding the npubs that may open flows to
    /// this Mac ([String], `InboundPeers`, same as app/). Absent: nobody may.
    static let inboundKey = "inbound"
}

/// One app -> tunnel request over sendProviderMessage (same as app/).
struct TunnelRequest: Codable {
    enum Kind: String, Codable { case status, control, log, memory }
    var kind: Kind
    var command: String? = nil
    var maxLines: Int? = nil
}

struct TunnelErrorReply: Codable { var error: String }
