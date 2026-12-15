import Foundation
import Yams

/// `.fips` names on the Mac (Tod 12-11, P0c): the Mac tunnel now answers
/// `<npub>.fips` the way the iOS tunnel does, for the `fips` domain only
/// (TunnelNetworkSettings, rust/src/dns.rs: nothing reaches real DNS). The
/// first Mac starter had `dns.enabled: false`, so a saved config is turned
/// on once, at the first launch of this version. A user who turns it off
/// again later keeps it off.
enum MacDNSUpgrade {
    static let versionKey = "fipsNodeMac.configVersion"
    /// 2: `.fips` names on.
    static let version = 2

    /// The config to run: `yaml` with `dns.enabled: true` if this is the first
    /// launch at `version` and it says false; else `yaml` unchanged.
    static func apply(_ yaml: String, _ d: UserDefaults = .standard) -> String {
        guard d.integer(forKey: versionKey) < version else { return yaml }
        d.set(version, forKey: versionKey)
        return dnsOn(yaml)
    }

    /// `yaml` with `dns.enabled: true`, when it says false. Anything else
    /// (unset, already true, a YAML that doesn't parse) is returned as is.
    static func dnsOn(_ yaml: String) -> String {
        guard case .mapping(var root)? = (try? Yams.compose(yaml: yaml)) ?? nil,
              case .mapping(var dns)? = root[Node("dns")],
              dns[Node("enabled")]?.bool == false else { return yaml }
        dns[Node("enabled")] = Node("true", Tag(.bool))
        root[Node("dns")] = .mapping(dns)
        return (try? Yams.serialize(node: .mapping(root))) ?? yaml
    }
}
