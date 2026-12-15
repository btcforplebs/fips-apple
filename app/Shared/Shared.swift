import Foundation

/// What the app and the tunnel extension agree on.
enum FipsNodeShared {
    /// The tunnel's bundle id: `<app id>.tunnel`, read from the running
    /// bundle so a dev copy re-signed under other ids (e.g. a test phone's
    /// already-approved `….spike`) still finds its own tunnel.
    static var tunnelBundle: String {
        let id = Bundle.main.bundleIdentifier ?? "com.havenapp.fipsnode"
        return id.hasSuffix(".tunnel") ? id : id + ".tunnel"
    }
    /// Keychain access group both targets list (team prefix included), from
    /// Info.plist `FipsNodeKeyGroup` (`$(DEVELOPMENT_TEAM).…` at build time).
    /// The node key lives here; App Groups can't be made through the ASC API, and
    /// the YAML travels in the VPN profile's providerConfiguration instead.
    static let keyAccessGroup = Bundle.main.object(forInfoDictionaryKey: "FipsNodeKeyGroup") as? String ?? ""
    /// providerConfiguration key holding the node YAML.
    static let yamlKey = "yaml"
    /// providerConfiguration key holding the npubs that may open flows to the
    /// phone ([String], `InboundPeers`). Absent: nobody may.
    static let inboundKey = "inbound"
}

/// One app -> tunnel request over sendProviderMessage. The answer is the
/// raw bytes the fipsnode lib gave (JSON or log text), or a JSON
/// `{"error": "..."}` when it failed.
struct TunnelRequest: Codable {
    enum Kind: String, Codable { case status, control, log, memory }
    var kind: Kind
    var command: String? = nil
    var maxLines: Int? = nil
}

struct TunnelErrorReply: Codable { var error: String }
