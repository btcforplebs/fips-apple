import Foundation
import Yams

/// The rules a node config must keep on this phone, checked when Settings or
/// the YAML editor saves and again before every start. Logen 08ebd49c (B):
/// the phone's IP never goes out on relays. Same rules as Tom's Android
/// (fips-node-android rust/src/rules.rs, A3):
///
/// - Nostr rendezvous answers only configured peers (`policy` not `open`);
/// - nothing is advertised: `node.rendezvous.nostr.advertise` and every
///   transport's `advertise_on_nostr` / `advertise` are off;
/// - no LAN addresses shared (`share_local_candidates` off);
/// - leaf-only, unless the Advanced switch "Help route for others" is on
///   (Logen f0b924a5): `node.leaf_only` must equal `!helpRoute`, so the YAML
///   editor can't turn routing on by itself; UDP only, on port 0;
/// - no key in the config; never damus or nos.lol.
enum ConfigRules {
    static let bannedRelayHosts = ["damus.io", "nos.lol"]
    /// Set only by the settings switch "Help route for others" (default off).
    static let helpRouteKey = "fipsNode.helpRoute"
    static var helpRoute: Bool { UserDefaults.standard.bool(forKey: helpRouteKey) }

    /// Why `yaml` may not be saved or run, or nil. A YAML that doesn't parse
    /// is left to the schema/engine check, which says why.
    static func problem(_ yaml: String, helpRoute: Bool = ConfigRules.helpRoute) -> String? {
        let lower = yaml.lowercased()
        if let host = bannedRelayHosts.first(where: { lower.contains($0) }) {
            return "This app does not use \(host). Remove it from the config."
        }
        if lower.range(of: #"nsec1[a-z0-9]{20,}"#, options: .regularExpression) != nil {
            return "A key does not belong in the config. The node key is kept in the Keychain."
        }
        guard let root = (try? Yams.compose(yaml: yaml)) ?? nil else { return nil }

        let nostr = root["node"]?["rendezvous"]?["nostr"]
        let relays = Array(nostr?["advert_relays"]?.sequence ?? []) + Array(nostr?["dm_relays"]?.sequence ?? [])
        for url in relays {
            let host = relayHost(url.string ?? "")
            if let b = bannedRelayHosts.first(where: { host == $0 || host.hasSuffix("." + $0) }) {
                return "This app does not use \(b). Remove it from the config."
            }
        }
        // Upstream default is open; only an explicit configured_only passes.
        let policy = nostr?["policy"]?.string ?? "open"
        if policy != "configured_only" {
            return "This phone only links to peers you add: keep node.rendezvous.nostr.policy: configured_only."
        }
        if nostr?["advertise"]?.bool != false {
            return "This phone never posts where it is: keep node.rendezvous.nostr.advertise: false."
        }
        if nostr?["share_local_candidates"]?.bool == true {
            return "This phone doesn't share its local addresses: keep share_local_candidates: false."
        }
        let leafOnly = root["node"]?["leaf_only"]?.bool ?? false // upstream default: routes
        if helpRoute, leafOnly {
            return "Help route for others is on: set node.leaf_only: false, or turn the switch off."
        }
        if !helpRoute, !leafOnly {
            return "This phone stays leaf-only unless Help route for others is on: keep node.leaf_only: true."
        }

        guard let transports = root["transports"]?.mapping else {
            return "Add transports.udp with bind_addr \"0.0.0.0:0\"."
        }
        for (k, _) in transports where k.string != "udp" {
            return "This app only uses UDP. Remove transports.\(k.string ?? "?") from the config."
        }
        guard let udp = root["transports"]?["udp"] else {
            return "Add transports.udp with bind_addr \"0.0.0.0:0\"."
        }
        // One unnamed instance, or named instances (a mapping of mappings).
        var instances: [(String, Node)] = []
        if let m = udp.mapping, !m.isEmpty, m.values.allSatisfy({ $0.mapping != nil }) {
            instances = m.map { ("transports.udp.\($0.key.string ?? "?")", $0.value) }
        } else {
            instances = [("transports.udp", udp)]
        }
        for (label, t) in instances {
            if t["advertise_on_nostr"]?.bool == true || t["advertise"]?.bool == true || t["public"]?.bool == true {
                return "\(label): this phone never posts its address. Turn advertise_on_nostr (and public) off."
            }
            guard let bind = t["bind_addr"]?.string else {
                return "\(label) needs bind_addr \"0.0.0.0:0\" (the default is the fixed port 2121)."
            }
            if bind.split(separator: ":").last.flatMap({ Int($0) }) != 0 {
                return "\(label): use port 0 (bind_addr \"0.0.0.0:0\"). A fixed port is an open door on a phone."
            }
        }
        return nil
    }

    /// Host of a relay URL, lowercased, percent-escapes decoded.
    static func relayHost(_ url: String) -> String {
        var rest = Substring(url)
        if let r = url.range(of: "://") { rest = url[r.upperBound...] }
        var host = rest.split(whereSeparator: { "/?#".contains($0) }).first.map(String.init) ?? ""
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        host = host.split(separator: ":").first.map(String.init) ?? ""
        host = host.removingPercentEncoding ?? host
        return host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
}
