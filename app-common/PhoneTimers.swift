import Foundation
import Yams

/// The link and session timers for a node that moves between networks
/// (net-switch fix 2, RESEARCH/FIPS_DNS_NET_SWITCH_2026_12_12.md). The
/// engine's defaults suit a server that stays put; a phone moves between
/// Wi-Fi and 5G, and a laptop Mac between Wi-Fi networks:
///
/// - `session.idle_timeout_secs: 900` (engine 90): a session to a peer
///   survives idle gaps, so the first packet on a new network does not wait
///   for a new handshake.
/// - `heartbeat_interval_secs: 5` (10) and `link_dead_timeout_secs: 12` (30):
///   a link the move broke is noticed in 12 s, not 30. The engine's own
///   re-check after a network change takes at most ~3 s, well inside it.
/// - `retry.max_backoff_secs: 30` (300): a lost peer is redialled within
///   30 s, not up to five minutes later.
///
/// Shared by the iPhone (NodeConfig v6, `add(to:npub:)` there) and the Mac
/// (MacConfigUpgrade v3).
enum PhoneTimers {
    /// As it sits under `node:` in a starter.
    static let block = """
          heartbeat_interval_secs: 5
          link_dead_timeout_secs: 12
          retry:
            max_backoff_secs: 30
          session:
            idle_timeout_secs: 900

        """

    /// `(path under node, value)`.
    static let values: [([String], Int)] = [
        (["heartbeat_interval_secs"], 5),
        (["link_dead_timeout_secs"], 12),
        (["retry", "max_backoff_secs"], 30),
        (["session", "idle_timeout_secs"], 900),
    ]

    /// `yaml` with every timer it does not set itself, rewritten through Yams
    /// with only the missing keys added. Unchanged when it sets them all,
    /// when it can't be read, when a key sits where a map should be, or when
    /// `valid` (the engine's check) refuses the result.
    static func addMissing(to yaml: String, valid: (String) -> Bool) -> String {
        guard let parsed = (try? Yams.compose(yaml: yaml)) ?? nil, case .mapping(var root) = parsed else { return yaml }
        var node: Node.Mapping
        switch root["node"] {
        case nil: node = [:]
        case .mapping(let m)?: node = m
        default: return yaml
        }
        var changed = false
        for (path, value) in values {
            guard let set = setting(path, value, in: node) else { return yaml }
            if let set { node = set; changed = true }
        }
        guard changed else { return yaml }
        root[Node("node")] = .mapping(node)
        guard let out = try? Yams.serialize(node: .mapping(root)) else { return yaml }
        return valid(out) ? out : yaml
    }

    /// `map` with `path` set to `value` if it is missing: `.some(nil)` when it
    /// is already there, `nil` when something that is not a map is in the way.
    private static func setting(_ path: [String], _ value: Int, in map: Node.Mapping) -> Node.Mapping?? {
        guard let key = path.first else { return nil }
        var map = map
        if path.count == 1 {
            if map[key] != nil { return .some(nil) }
            map[Node(key)] = Node(String(value), Tag(.int))
            return .some(map)
        }
        let inner: Node.Mapping
        switch map[key] {
        case nil: inner = [:]
        case .mapping(let m)?: inner = m
        default: return nil
        }
        guard let next = setting(Array(path.dropFirst()), value, in: inner) else { return nil }
        guard let set = next else { return .some(nil) }
        map[Node(key)] = .mapping(set)
        return .some(map)
    }
}
