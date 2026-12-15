import Foundation
import Yams

/// The rules a node config must keep on the Mac, checked when Settings
/// saves and again before every start. Since Tod 12-12 (Logen FIPS-MAIN
/// f14d9814 "mac should act like phone does", replacing the old home-Mac rule
/// that kept Nostr off) these are the iPhone's rules (app/App/ConfigRules.swift),
/// with the Mac's two differences: a full node, and a fixed port.
///
/// - Nostr rendezvous answers only configured peers (`policy:
///   configured_only`, upstream's default is open); nothing advertised
///   (`advertise: false`); no LAN addresses shared (`share_local_candidates`
///   off). Nostr may also be off (`enabled: false`), as every Mac config was
///   before v4;
/// - nothing advertised on any transport (`advertise_on_nostr`, `advertise`,
///   `public` all off);
/// - UDP only, on a FIXED port (the QR carries it; port 0 would change it
///   every start and break the phone's saved peer);
/// - no key in the config; never damus or nos.lol;
/// - no router port mapping (UPnP, NAT-PMP, PCP): upstream a1ad22cd4 has none,
///   and any key naming one is refused, so a future upstream switch can't
///   open the home router or learn the public IP (Tod dbd1ba75).
///
/// Unlike the phone the Mac is a full node, not leaf-only.
enum MacConfigRules {
    static let bannedRelayHosts = ["damus.io", "nos.lol"]

    static func problem(_ yaml: String) -> String? {
        let lower = yaml.lowercased()
        if let host = bannedRelayHosts.first(where: { lower.contains($0) }) {
            return "This app does not use \(host). Remove it from the config."
        }
        if lower.range(of: #"nsec1[a-z0-9]{20,}"#, options: .regularExpression) != nil {
            return "A key does not belong in the config."
        }
        if lower.range(of: #"(upnp|nat[_-]?pmp|\bpcp\b|port[_-]?mapping|port[_-]?forward)"#, options: .regularExpression) != nil {
            return "This Mac never asks the router to open a port (UPnP, NAT-PMP, PCP). Remove that setting."
        }
        guard let root = (try? Yams.compose(yaml: yaml)) ?? nil else { return nil }

        let nostr = root["node"]?["rendezvous"]?["nostr"]
        for url in Array(nostr?["advert_relays"]?.sequence ?? []) + Array(nostr?["dm_relays"]?.sequence ?? []) {
            let host = relayHost(url.string ?? "")
            if let b = bannedRelayHosts.first(where: { host == $0 || host.hasSuffix("." + $0) }) {
                return "This app does not use \(b). Remove it from the config."
            }
        }
        if nostr?["enabled"]?.bool != false {
            // On (upstream's default when unset): the iPhone's rules.
            if nostr?["policy"]?.string != "configured_only" {
                return "This Mac only links to peers you add: keep node.rendezvous.nostr.policy: configured_only."
            }
            if nostr?["advertise"]?.bool != false {
                return "This Mac never posts where it is: keep node.rendezvous.nostr.advertise: false."
            }
        }
        if nostr?["share_local_candidates"]?.bool == true {
            return "This Mac doesn't share its local addresses: keep share_local_candidates: false."
        }
        if let p = nostr?["policy"]?.string, p != "configured_only" {
            return "This Mac only links to peers you add: keep node.rendezvous.nostr.policy: configured_only."
        }
        if nostr?["advertise"]?.bool == true {
            return "This Mac never posts where it is: keep node.rendezvous.nostr.advertise: false."
        }

        guard let transports = root["transports"]?.mapping else {
            return "Add transports.udp with a fixed bind_addr, such as \"0.0.0.0:41234\"."
        }
        for (k, _) in transports where k.string != "udp" {
            return "This app only uses UDP. Remove transports.\(k.string ?? "?") from the config."
        }
        guard let udp = root["transports"]?["udp"] else {
            return "Add transports.udp with a fixed bind_addr, such as \"0.0.0.0:41234\"."
        }
        if let m = udp.mapping, !m.isEmpty, m.values.allSatisfy({ $0.mapping != nil }) {
            return "Use one transports.udp (the QR carries one port)."
        }
        if udp["advertise_on_nostr"]?.bool == true || udp["advertise"]?.bool == true || udp["public"]?.bool == true {
            return "transports.udp: this Mac never posts its address. Turn advertise_on_nostr (and public) off."
        }
        guard let port = udpPort(root) else {
            return "transports.udp needs bind_addr with a fixed port, such as \"0.0.0.0:41234\"."
        }
        if port == 0 {
            return "Use a fixed port in transports.udp.bind_addr: the phone saves it from the QR."
        }
        return nil
    }

    /// The UDP port in transports.udp.bind_addr, or nil.
    static func udpPort(_ yaml: String) -> Int? {
        guard let root = (try? Yams.compose(yaml: yaml)) ?? nil else { return nil }
        return udpPort(root)
    }

    private static func udpPort(_ root: Node) -> Int? {
        guard let bind = root["transports"]?["udp"]?["bind_addr"]?.string else { return nil }
        return bind.split(separator: ":").last.flatMap { Int($0) }
    }

    /// Host of a relay URL, lowercased, percent-escapes decoded (the
    /// iPhone's ConfigRules.relayHost).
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
