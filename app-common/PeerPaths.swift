import Foundation
import FipsNodeSettings

/// One `show_peers` row with every path fips holds to it, as fips-android's
/// `NodeStatus.Peer` + `Path` read it (PeersScreen's "Linked now"). The
/// engine writes `paths` per row (`control/queries.rs` `render_paths`).
struct LinkedPeer: Equatable, Identifiable {
    var npub: String
    var displayName: String
    var connected: Bool
    var transportType: String
    var transportAddr: String
    var srttMs: Double?
    var lastSeenMs: UInt64
    var authenticatedAtMs: UInt64
    var paths: [PeerPath]

    var id: String { npub.isEmpty ? transportAddr : npub }
}

/// One transport fips holds to a peer, with its link numbers.
struct PeerPath: Equatable {
    /// "udp", "tcp", "ble".
    var transportType: String
    /// The transport instance name, or empty.
    var instance: String
    var addr: String
    /// "probing", "live", "suspect", "dead".
    var state: String
    var active: Bool
    /// "normal" or "backup".
    var role: String
    var minRttMs: UInt64?
    var etx: Double
    /// Lower is better; nil until measured.
    var score: Double?

    /// The lane as the app names it. On iOS the Bluetooth lane relays over
    /// `[::1]` and the Nearby LAN lane over `127.0.0.1` (Ways.classify).
    var lane: Lane {
        if transportType == "ble" || addr.hasPrefix("[::1]:") { return .bluetooth }
        if addr.hasPrefix("127.0.0.1:") || Ways.isLocal(addr) { return .lan }
        return transportType == "tcp" ? .tcp : .udp
    }

    enum Lane: Equatable { case bluetooth, lan, udp, tcp }

    var title: String {
        switch lane {
        case .bluetooth: return "Bluetooth"
        case .lan: return "LAN · UDP"
        case .udp: return "Internet · UDP"
        case .tcp: return "Internet · TCP"
        }
    }

    var glyph: String {
        switch lane {
        case .bluetooth: return "antenna.radiowaves.left.and.right"
        case .lan: return "wifi"
        case .udp, .tcp: return "globe"
        }
    }

    /// The word after the title: fips-android's tag rules.
    var tag: (word: String, warn: Bool)? {
        if active { return ("active", false) }
        if state == "dead" || state == "suspect" { return (state, true) }
        if state == "live" { return ("standby", false) }
        return state.isEmpty ? nil : (state, false)
    }

    /// "etx 1.10 · score 1.46 · 162.243.8.222:2121". An IPv6 or loopback
    /// address means nothing to a person; an IPv4 one is worth a glance.
    static func detail(etx: Double, score: Double?, address: String?) -> String {
        var parts: [String] = []
        if etx > 0 { parts.append(String(format: "etx %.2f", etx)) }
        if let score { parts.append(String(format: "score %.2f", score)) }
        if let address, !address.hasPrefix("["), !address.hasPrefix("127."),
           address.filter({ $0 == ":" }).count == 1 { parts.append(address) }
        return parts.joined(separator: " · ")
    }
}

enum PeerPaths {
    /// Parse a `show_peers` reply (`{"peers":[…]}` or `{"data":{"peers":[…]}}`).
    static func parse(_ data: Data) -> [LinkedPeer] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let body = (root["data"] as? [String: Any]) ?? root
        guard let rows = body["peers"] as? [[String: Any]] else { return [] }
        return rows.map { p in
            let s = { (k: String) in p[k] as? String ?? "" }
            let paths = (p["paths"] as? [[String: Any]] ?? []).map { x in
                PeerPath(
                    transportType: x["transport_type"] as? String ?? "",
                    instance: x["transport"] as? String ?? "",
                    addr: x["addr"] as? String ?? "",
                    state: x["state"] as? String ?? "",
                    active: x["active"] as? Bool ?? false,
                    role: x["role"] as? String ?? "",
                    minRttMs: (x["min_rtt_ms"] as? NSNumber)?.uint64Value,
                    etx: (x["etx"] as? NSNumber)?.doubleValue ?? 0,
                    score: (x["score"] as? NSNumber)?.doubleValue
                )
            }
            let conn = p["connectivity"] as? String
            return LinkedPeer(
                npub: s("npub"),
                displayName: s("display_name"),
                connected: conn == nil || conn == "connected",
                transportType: s("transport_type"),
                transportAddr: s("transport_addr"),
                srttMs: ((p["mmp"] as? [String: Any])?["srtt_ms"] as? NSNumber)?.doubleValue,
                lastSeenMs: (p["last_seen_ms"] as? NSNumber)?.uint64Value ?? 0,
                authenticatedAtMs: (p["authenticated_at_ms"] as? NSNumber)?.uint64Value ?? 0,
                paths: paths
            )
        }
    }

    /// The paths to draw for a peer: the active one first. A row with no
    /// `paths` (an older engine) shows the one transport it named.
    static func shown(_ p: LinkedPeer) -> [PeerPath] {
        let paths = p.paths.isEmpty && !p.transportType.isEmpty
            ? [PeerPath(transportType: p.transportType, instance: "", addr: p.transportAddr,
                        state: p.connected ? "live" : "", active: p.connected, role: "",
                        minRttMs: nil, etx: 0, score: nil)]
            : p.paths
        return paths.enumerated().sorted { a, b in
            a.element.active != b.element.active ? a.element.active : a.offset < b.offset
        }.map(\.element)
    }

    /// The best round trip among linked peers (Home's "Best ping").
    static func bestRTT(_ peers: [LinkedPeer]) -> Double? {
        peers.filter(\.connected).compactMap(\.srttMs).min()
    }
}

/// The public nodes this phone may link to by default: the droplet, the
/// join.fips.network nodes PublicBootstrap picked, and the iris seeds.
enum PublicPeers {
    struct Entry: Equatable { let name: String; let npub: String }

    static var all: [Entry] {
        (PublicNodes.middle.map { [Entry(name: "btcforplebs", npub: $0.npub)] } ?? [])
            + PublicBootstrap.recommended.map { Entry(name: $0.name, npub: $0.npub) }
            + PublicNodes.irisSeeds.map { Entry(name: $0.alias, npub: $0.npub) }
    }

    static func isPublic(_ npub: String) -> Bool {
        let n = npub.lowercased()
        return all.contains { $0.npub == n }
    }

    static func name(_ npub: String) -> String? {
        let n = npub.lowercased()
        return all.first { $0.npub == n }?.name
    }

    /// The public nodes in this config, in the config's order.
    static func inConfig(_ peers: [FipsNodeSettings.Peer]) -> [Entry] {
        peers.compactMap { p in name(p.npub).map { Entry(name: $0, npub: p.npub.lowercased()) } }
    }
}

/// Numbers as people read them (fips-android `Format`).
enum NodeFormat {
    static func duration(_ seconds: UInt64) -> String {
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<3_600: return "\(seconds / 60)m"
        case ..<86_400: return "\(seconds / 3_600)h \(seconds % 3_600 / 60)m"
        default: return "\(seconds / 86_400)d \(seconds % 86_400 / 3_600)h"
        }
    }

    static func ms(_ ms: Double) -> String {
        ms < 10 ? String(format: "%.1f ms", ms) : "\(Int(ms)) ms"
    }

    /// `npub1abcd…wxyz`.
    static func short(_ npub: String) -> String {
        npub.count > 20 ? "\(npub.prefix(10))…\(npub.suffix(6))" : npub
    }
}
