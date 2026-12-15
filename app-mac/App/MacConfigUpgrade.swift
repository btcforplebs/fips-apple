import Foundation
import Yams
import FipsNodeSettings

/// Config version 3 on the Mac (Tod 12-12, Logen FIPS-MAIN 3a63e4dc: catch
/// the Mac up to the iPhone's build 9):
///
/// - every saved config gets the iPhone's link timers it does not set itself
///   (`PhoneTimers`: a link the network move broke is noticed in 12 s, a lost
///   peer redialled within 30 s). A laptop Mac moves between networks too.
///   Nothing else in the config changes, peers included.
/// - an unedited starter (`v2(port:)`, as the app wrote it) becomes the v3
///   starter on the same port: the timers plus our droplet
///   (`PublicNodes.middle`), dialed directly (`via_nostr: false`), so the
///   Mac reaches the mesh with no phone
///   linked. Nothing goes to relays (Nostr stays off, Logen's B) and no
///   outside node is dialed: only our own middle node, as on the iPhone. An
///   edited config keeps its peers.
///
/// Version 4 (Tod 12-12, Logen FIPS-MAIN f14d9814 "mac should act like phone
/// does", replacing the home-Mac rule against sending anything out): every
/// Mac config moves to the iPhone's defaults (NodeConfig v6):
///
/// - Nostr rendezvous on, as the iPhone has it: `configured_only`, nothing
///   advertised, no local candidates (MacConfigRules keeps those);
/// - offchain.pub as an advert relay, and the two join.fips.network public
///   nodes `PublicBootstrap` picks for this node's npub, dialed `via_nostr`;
/// - peers the user added are kept; the fixed UDP port (the QR carries it)
///   and the full node (not leaf-only) stay as they were.
///
/// The picks need the node's npub: with none (the Keychain locked), the
/// config stays at 3 and upgrades on a later launch, as the iPhone's v4 does.
///
/// Version 5 (Tod 12-12, Logen FIPS-MAIN c17e4af6): join.fips.network by
/// default, no droplet, as the iPhone's v7. The starter is v4 without the
/// droplet. Any starter the app wrote and nobody edited (v2, v1 as
/// MacDNSUpgrade rewrote it, v3, v4, or the peerless base) becomes it, on
/// the same port; an edited config keeps its peers, droplet included. An
/// unedited v1/v2 with no npub yet goes to the peerless base (no droplet)
/// and gets the picks on a later launch.
enum MacConfigUpgrade {
    /// Shares `MacDNSUpgrade.versionKey` (2 = `.fips` names on).
    static let version = 5

    /// The config to run: `yaml` upgraded once per version, at the first
    /// launch at it. `valid` is the engine's check (FipsNodeValidateConfig):
    /// a rewrite it refuses is dropped and the saved config kept.
    static func apply(_ yaml: String, _ d: UserDefaults = .standard, npub: String? = nil, valid: (String) -> Bool) -> String {
        var out = yaml
        if d.integer(forKey: MacDNSUpgrade.versionKey) < 3 {
            d.set(3, forKey: MacDNSUpgrade.versionKey)
            if let port = MacConfigRules.udpPort(out), unedited(out, port: port) { out = base(port: port) }
            else { out = PhoneTimers.addMissing(to: out, valid: valid) }
        }
        let from = d.integer(forKey: MacDNSUpgrade.versionKey)
        guard from < version, let npub else { return out }
        d.set(version, forKey: MacDNSUpgrade.versionKey)
        if let port = MacConfigRules.udpPort(out),
           [v3(port: port), base(port: port), starterV4(port: port, npub: npub)].contains(out) {
            return starter(port: port, npub: npub)
        }
        guard from < 4 else { return out }
        let next = phoneDefaults(out, npub: npub)
        return next != out && valid(next) ? next : out
    }

    /// The v5 starter: the base with this node's two public picks as its
    /// only peers.
    static func starter(port: Int, npub: String) -> String {
        let empty = "peers: []\n"
        let b = base(port: port)
        precondition(b.hasSuffix(empty))
        return b.dropLast(empty.count) + "peers:\n" + PublicBootstrap.peersYAML(ownNpub: npub)
    }

    /// The v5 starter before the npub is known: the v4 starter with no peers
    /// (no droplet, no picks). Nostr on as the iPhone has it, offchain.pub
    /// for the public nodes' adverts, the iPhone's timers, the fixed port.
    static func base(port: Int) -> String {
        let droplet = "peers:\n" + dropletYAML
        let v4 = starterV4(port: port, npub: "")
        precondition(v4.contains(droplet))
        let picks = PublicBootstrap.peersYAML(ownNpub: "")
        precondition(v4.hasSuffix(picks))
        return String(v4.dropLast(picks.count)).replacingOccurrences(of: droplet, with: "peers: []\n")
    }

    /// The v4 starter: v3 with Nostr on as the iPhone has it, offchain.pub
    /// for the public nodes' adverts, and this node's two public picks after
    /// the droplet.
    static func starterV4(port: Int, npub: String) -> String {
        let off = "    enabled: false\n"
        let relays = #"advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]"#
        let withOffchain = #"advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com", ""# + PublicBootstrap.advertRelay + #""]"#
        let v3 = v3(port: port)
        precondition(v3.contains(off) && v3.contains(relays))
        return v3.replacingOccurrences(of: off, with: "    enabled: true\n")
            .replacingOccurrences(of: relays, with: withOffchain) + PublicBootstrap.peersYAML(ownNpub: npub)
    }

    /// An edited config moved to the iPhone's defaults (above), through Yams
    /// (comments go; flow lists become block lists). Peers are kept; a public
    /// pick already listed is not added twice. A YAML that doesn't parse, or
    /// that has no `node.rendezvous.nostr`, is returned as is.
    static func phoneDefaults(_ yaml: String, npub: String) -> String {
        guard case .mapping(var root)? = (try? Yams.compose(yaml: yaml)) ?? nil,
              case .mapping(var node)? = root[Node("node")],
              case .mapping(var rv)? = node[Node("rendezvous")],
              case .mapping(var nostr)? = rv[Node("nostr")] else { return yaml }
        nostr[Node("enabled")] = Node("true", Tag(.bool))
        nostr[Node("advertise")] = Node("false", Tag(.bool))
        nostr[Node("policy")] = Node("configured_only")
        nostr[Node("share_local_candidates")] = Node("false", Tag(.bool))
        var relays = Array(nostr[Node("advert_relays")]?.sequence ?? [])
        if relays.isEmpty { relays = ["wss://relay.primal.net", "wss://relay.btcforplebs.com"].map { Node($0) } }
        if !relays.contains(where: { $0.string == PublicBootstrap.advertRelay }) { relays.append(Node(PublicBootstrap.advertRelay)) }
        nostr[Node("advert_relays")] = .sequence(Node.Sequence(relays))
        rv[Node("nostr")] = .mapping(nostr)
        node[Node("rendezvous")] = .mapping(rv)
        root[Node("node")] = .mapping(node)

        var peers = Array(root[Node("peers")]?.sequence ?? [])
        let have = Set(peers.compactMap { $0["npub"]?.string })
        guard case .sequence(let picks)? = ((try? Yams.compose(yaml: "peers:\n" + PublicBootstrap.peersYAML(ownNpub: npub))) ?? nil)?[Node("peers")]
        else { return yaml }
        peers += picks.filter { !have.contains($0["npub"]?.string ?? "") }
        root[Node("peers")] = .sequence(Node.Sequence(peers))
        return (try? Yams.serialize(node: .mapping(root))) ?? yaml
    }

    /// `yaml` is a starter as the app wrote it: v2, or v1 as MacDNSUpgrade
    /// rewrote it (Yams turns its relay lists into block lists, Tron L1).
    static func unedited(_ yaml: String, port: Int) -> Bool {
        yaml == v2(port: port) || yaml == MacDNSUpgrade.dnsOn(v1(port: port))
    }

    /// The v1 starter (before e9e93b5): v2 with `.fips` names off.
    static func v1(port: Int) -> String {
        let on = "dns:\n  enabled: true\n"
        precondition(v2(port: port).contains(on))
        return v2(port: port).replacingOccurrences(of: on, with: "dns:\n  enabled: false\n")
    }

    /// The v3 starter (no longer written): v2 with the timers under `node:`
    /// and the droplet as its one peer.
    static func v3(port: Int) -> String {
        let head = "node:\n"
        let v2 = v2(port: port)
        precondition(v2.hasPrefix(head) && v2.hasSuffix("peers: []\n"))
        return head + PhoneTimers.block + v2.dropFirst(head.count).dropLast("peers: []\n".count)
            + "peers:\n" + dropletYAML
    }

    /// `PublicNodes.middle` as a peer entry under `peers:`, as the iPhone's starter lists it.
    static var dropletYAML: String {
        guard let m = PublicNodes.middle else { return "" }
        return """
              - npub: "\(m.npub)"
                alias: "\(m.alias)"
                addresses:
                  - transport: udp
                    addr: "\(m.addr)"
                connect_policy: auto_connect
                via_nostr: false

            """
    }

    /// The v2 starter: a full node (not leaf-only) on one fixed UDP port,
    /// Nostr off, nothing advertised, `.fips` names on, no peers.
    static func v2(port: Int) -> String {
        """
        node:
          rendezvous:
            nostr:
              enabled: false
              advertise: false
              policy: configured_only
              share_local_candidates: false
              advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
              dm_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
        dns:
          enabled: true
        transports:
          udp:
            bind_addr: "0.0.0.0:\(port)"
            advertise_on_nostr: false
            public: false
        peers: []

        """
    }
}
