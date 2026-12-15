import Foundation
import Yams
import FipsNode
import FipsNodeSettings

/// The node YAML, kept in the app's defaults and handed to the tunnel in the
/// VPN profile. First run writes the defaults below.
enum NodeConfig {
    static let defaultsKey = "fipsNode.yaml"
    static let versionKey = "fipsNode.configVersion"
    /// 2: Logen's B (08ebd49c), nothing advertised. Version 1 starters were
    /// written by the app before any run and never edited, so they are replaced.
    /// 3: `.fips` names on (dns.enabled: true).
    /// 4: zero setup (Tod 12-09): a fresh install dials the droplet. Only a
    /// fresh install gets it; any saved config keeps its peers.
    /// 5: also two of join.fips.network's recommended nodes, picked by npub
    /// hash and dialed via their Nostr adverts (PublicBootstrap, Tod 12-10,
    /// like fips-android). Needs the node's npub, so a run without one (the
    /// Keychain locked on first launch) writes v4 and upgrades next time. An
    /// unedited v4 starter upgrades; an edited config is never touched.
    /// 6: phone timers (net-switch fix 2, Tod 12-12, Logen 0a45c221):
    /// `PhoneTimers`. Every saved config gets the ones it does not set
    /// itself; nothing else in it changes, peers included. They are engine
    /// tuning, not a user choice, and the phone that needs them most
    /// (Logen's) runs an edited config. An unedited v5 starter becomes the v6
    /// starter word for word.
    /// 7: join.fips.network by default, no droplet (Tod 12-12, Logen FIPS-MAIN
    /// c17e4af6). The starter is v6 without the droplet: the two PublicBootstrap
    /// picks via their Nostr adverts, Nostr on the way fips-android has it
    /// (enabled, nothing advertised, configured_only). Any starter the app
    /// wrote and the user never edited (v4, v5, v6, or v7's peerless base)
    /// becomes the v7 starter; an edited config keeps its peers, droplet
    /// included. Without the npub the base is written, and the picks are
    /// added at the first launch that has it.
    static let version = 7

    /// `npub` is the node's mesh npub, or nil when the key can't be read.
    static func loadOrCreate(_ d: UserDefaults = .standard, npub: String?) -> String {
        let saved = d.string(forKey: defaultsKey) ?? ""
        let v = d.integer(forKey: versionKey)
        guard !saved.isEmpty else {
            let fresh = npub.map(starter(npub:)) ?? starterBase
            save(fresh, d)
            d.set(version, forKey: versionKey)
            return fresh
        }
        if isUneditedStarter(saved, npub: npub) {
            // Today's starter. The picks need the npub: without it a starter
            // stays as it is (a v4 keeps dialing the droplet rather than go
            // peerless, Tron L2) until a launch that has it.
            guard let npub else { return saved }
            let next = starter(npub: npub)
            if next != saved { save(next, d) }
            d.set(version, forKey: versionKey)
            return next
        }
        // v3+, or edited by the user: kept, peers included. An unedited
        // v1/v2 starter: dns on as v3 did, still no peers added.
        let kept = v >= 3 || (v == 2 && saved != starterYAMLv2) ? saved : starterYAMLv3
        // Without the npub a v5/v6 starter can't be told from an edited
        // config, so the version stays below 7 and the next launch looks again.
        // A v5 starter waits too: the timers' Yams rewrite would make it look
        // edited for good (Tron L1).
        if npub == nil, v == 5 { return saved }
        let target = npub == nil ? 6 : version
        guard v < target else { return kept }
        let next = v < 6 ? PhoneTimers.add(to: kept, npub: npub) : kept
        if next != saved { save(next, d) }
        d.set(target, forKey: versionKey)
        return next
    }

    /// `yaml` is a starter as some version of the app wrote it and nobody
    /// edited: v4 (the droplet), v5 and v6 (the droplet and the picks for
    /// `npub`), today's starter, or its peerless base.
    static func isUneditedStarter(_ yaml: String, npub: String?) -> Bool {
        if yaml == starterYAMLv4 || yaml == starterBase { return true }
        guard let npub else { return false }
        return yaml == starterV5(npub: npub) || yaml == starterV6(npub: npub) || yaml == starter(npub: npub)
    }

    static func save(_ yaml: String, _ d: UserDefaults = .standard) { d.set(yaml, forKey: defaultsKey) }

    /// The v7 starter for the node with `npub`: the base with its two
    /// PublicBootstrap picks as the only peers.
    static func starter(npub: String) -> String {
        let empty = "peers: []\n"
        precondition(starterBase.hasSuffix(empty))
        return starterBase.dropLast(empty.count) + "peers:\n" + PublicBootstrap.peersYAML(ownNpub: npub)
    }

    /// The v7 starter before the npub is known: v6 with no peers (no droplet,
    /// no picks). Leaf-only, the phone timers, Nostr on to read the public
    /// nodes' adverts (offchain.pub, where they are), nothing advertised.
    static var starterBase: String {
        let head = "node:\n  leaf_only: true\n"
        let droplet = "peers:\n" + dropletPeerYAML
        precondition(starterYAMLv4.hasPrefix(head) && starterYAMLv4.contains(droplet))
        let body = withOffchain(starterYAMLv4).replacingOccurrences(of: droplet, with: "peers: []\n")
        return head + PhoneTimers.block + body.dropFirst(head.count)
    }

    /// The droplet's entry under `peers:` in the v4-v6 starters.
    static let dropletPeerYAML = """
          - npub: "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73"
            alias: "FIPS Public (btcforplebs)"
            addresses:
              - transport: udp
                addr: "162.243.8.222:2121"
            connect_policy: auto_connect
            via_nostr: false

        """

    /// `yaml` with offchain.pub added after the two advert relays.
    private static func withOffchain(_ yaml: String) -> String {
        let relays = #"advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]"#
        let with = #"advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com", ""# + PublicBootstrap.advertRelay + #""]"#
        precondition(yaml.contains(relays))
        return yaml.replacingOccurrences(of: relays, with: with)
    }

    /// The v6 starter for the node with `npub`: v5 with `PhoneTimers`.
    static func starterV6(npub: String) -> String {
        let head = "node:\n  leaf_only: true\n"
        let v5 = starterV5(npub: npub)
        precondition(v5.hasPrefix(head))
        return head + PhoneTimers.block + v5.dropFirst(head.count)
    }

    /// The v5 starter for the node with `npub`: v4 (the droplet) plus its two
    /// PublicBootstrap picks, dialed `via_nostr`, and offchain.pub as an
    /// advert relay because that is where their adverts are. Still nothing
    /// advertised and configured_only: the picks are configured peers.
    static func starterV5(npub: String) -> String {
        withOffchain(starterYAMLv4) + PublicBootstrap.peersYAML(ownNpub: npub)
    }

    /// Leaf-only; UDP on port 0 (a fresh random port each start); Nostr
    /// rendezvous on primal + btcforplebs that only answers peers added under
    /// Advanced, with nothing advertised, so the phone's IP never goes out on
    /// relays (Logen 08ebd49c). Same as Tom's Android A3. ConfigRules keeps it so.
    /// The v4 starter, and v5's base (no longer written). One peer: the droplet (`PublicNodes.middle`), dialed directly over UDP
    /// (`via_nostr: false`), so the phone reaches the mesh with no setup and
    /// still only dials out.
    static let starterYAMLv4 = """
        node:
          leaf_only: true
          rendezvous:
            nostr:
              enabled: true
              advertise: false
              policy: configured_only
              share_local_candidates: false
              advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
              dm_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
        dns:
          enabled: true
        transports:
          udp:
            bind_addr: "0.0.0.0:0"
            advertise_on_nostr: false
            public: false
        peers:
          - npub: "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73"
            alias: "FIPS Public (btcforplebs)"
            addresses:
              - transport: udp
                addr: "162.243.8.222:2121"
            connect_policy: auto_connect
            via_nostr: false

        """

    /// The v3 starter (no peers). Unedited v1/v2 starters move to this, not to
    /// v4, so no existing install gains a peer.
    static let starterYAMLv3 = """
        node:
          leaf_only: true
          rendezvous:
            nostr:
              enabled: true
              advertise: false
              policy: configured_only
              share_local_candidates: false
              advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
              dm_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
        dns:
          enabled: true
        transports:
          udp:
            bind_addr: "0.0.0.0:0"
            advertise_on_nostr: false
            public: false
        peers: []

        """

    /// The v2 starter (dns off), replaced by v3 when never edited.
    static let starterYAMLv2 = """
        node:
          leaf_only: true
          rendezvous:
            nostr:
              enabled: true
              advertise: false
              policy: configured_only
              share_local_candidates: false
              advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
              dm_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
        dns:
          enabled: false
        transports:
          udp:
            bind_addr: "0.0.0.0:0"
            advertise_on_nostr: false
            public: false
        peers: []

        """
}

extension PhoneTimers {
    /// `yaml` with every timer it does not set itself (`addMissing`). An
    /// unedited v5 starter gives the v6 starter as written. Unchanged when
    /// the result would not start the node.
    static func add(to yaml: String, npub: String?) -> String {
        if let npub, yaml == NodeConfig.starterV5(npub: npub) { return NodeConfig.starterV6(npub: npub) }
        return addMissing(to: yaml) { out in
            var err: UnsafeMutablePointer<CChar>?
            let rc = FipsNodeValidateConfig(out, &err)
            FipsNodeFreeString(err)
            return rc == 0
        }
    }
}
