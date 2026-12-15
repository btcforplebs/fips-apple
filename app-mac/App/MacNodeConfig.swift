import Foundation
import FipsNode
import FipsNodeSettings

/// The node YAML, kept in the app's defaults and handed to the tunnel in the
/// VPN profile. First run writes the starter below.
enum MacNodeConfig {
    static let defaultsKey = "fipsNodeMac.yaml"

    /// First run writes the starter (MacConfigUpgrade v5): the iPhone's
    /// defaults on a full node (not leaf-only) with one fixed UDP port,
    /// picked once, that the QR carries. Nostr on, answering only configured
    /// peers, nothing advertised; two join.fips.network public nodes via
    /// their adverts, no droplet. `.fips` names on; the iPhone's timers.
    /// `npub` is the node's mesh npub, or nil when the key can't be read: the
    /// public-node picks wait for it (the peerless base until then).
    static func loadOrCreate(_ d: UserDefaults = .standard, npub: String?) -> String {
        if let s = d.string(forKey: defaultsKey), !s.isEmpty {
            let next = MacConfigUpgrade.apply(MacDNSUpgrade.apply(s, d), d, npub: npub, valid: engineAccepts)
            if next != s { d.set(next, forKey: defaultsKey) }
            return next
        }
        let port = Int.random(in: 20000...60999)
        let s = npub.map { MacConfigUpgrade.starter(port: port, npub: $0) } ?? MacConfigUpgrade.base(port: port)
        d.set(s, forKey: defaultsKey)
        d.set(npub == nil ? 3 : MacConfigUpgrade.version, forKey: MacDNSUpgrade.versionKey)
        return s
    }

    /// The engine's own check, so an upgrade never saves a config it would not start.
    static func engineAccepts(_ yaml: String) -> Bool {
        var err: UnsafeMutablePointer<CChar>?
        let rc = FipsNodeValidateConfig(yaml, &err)
        FipsNodeFreeString(err)
        return rc == 0
    }

    static func save(_ yaml: String) { UserDefaults.standard.set(yaml, forKey: defaultsKey) }
}
