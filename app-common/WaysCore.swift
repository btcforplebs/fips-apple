import Foundation
import Observation
import FipsNodeStatus
import FipsNodeSettings

/// "Ways to connect", after fips-android's LanesScreen: one row per way this
/// node reaches others, with its switch where it has one and what it is doing
/// now (links, traffic, round trip), read from the engine's show_peers.
enum Way: String, CaseIterable, Identifiable {
    case lan, bluetooth, publicNodes, droplet, manual
    var id: String { rawValue }

    var title: String {
        switch self {
        case .lan: return "LAN"
        case .bluetooth: return "Bluetooth"
        case .publicNodes: return "Public nodes"
        case .droplet: return "btcforplebs node"
        case .manual: return "Peers you added"
        }
    }

    var hint: String {
        switch self {
        case .lan: return "Neighbours on the same Wi-Fi or hotspot, found by Bonjour."
        case .bluetooth: return "FIPS phones in Bluetooth range, no internet needed."
        case .publicNodes: return "Two join.fips.network nodes, found from their Nostr adverts."
        case .droplet: return "The public btcforplebs node, dialed directly."
        case .manual: return "Peers from Link a Device or added by hand."
        }
    }

    var glyph: String {
        switch self {
        case .lan: return "wifi"
        case .bluetooth: return "antenna.radiowaves.left.and.right"
        case .publicNodes: return "globe"
        case .droplet: return "server.rack"
        case .manual: return "person.2"
        }
    }
}

/// What one way carries now.
struct WayStats: Equatable {
    /// Direct peers on this way (show_peers rows).
    var peers = 0
    /// Of those, the ones whose link is up (`connectivity` "connected").
    var linked = 0
    var bytesSent: UInt64 = 0
    var bytesRecv: UInt64 = 0
    /// The best measured round trip among linked peers.
    var bestRTTms: Double?
}

/// Sorting peers into ways. Pure, so it is tested without a tunnel.
enum Ways {
    /// The bridge port's relay range (BridgeControl.relayPorts): another app
    /// carrying the hop, not one of these ways.
    static let bridgePorts: ClosedRange<Int> = 42100...42899

    /// The way a show_peers row came in on. The address decides the local
    /// lanes (a radio relay is `[::1]`, a Nearby relay `127.0.0.1`, a LAN
    /// neighbour a private or link-local address); internet peers go by npub.
    static func classify(_ p: FipsNodeStatus.Peer, droplet: String?, publicNpubs: Set<String>) -> Way? {
        let addr = p.transportAddr ?? ""
        if p.transportType == "ble" || addr.hasPrefix("[::1]:") { return .bluetooth }
        if addr.hasPrefix("127.0.0.1:") {
            let port = Int(addr.split(separator: ":").last ?? "") ?? 0
            return bridgePorts.contains(port) ? nil : .lan
        }
        if isLocal(addr) { return .lan }
        if let npub = p.npub {
            if npub == droplet { return .droplet }
            if publicNpubs.contains(npub) { return .publicNodes }
        }
        return .manual
    }

    /// Private or link-local IPv4 (NearbyLAN's rule), or link-local / ULA IPv6.
    static func isLocal(_ addr: String) -> Bool {
        var host = addr
        if host.hasPrefix("[") { host = String(host.dropFirst().prefix { $0 != "]" }) }
        else if let c = host.lastIndex(of: ":") { host = String(host[..<c]) }
        let lower = host.lowercased()
        if lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd") { return lower.contains(":") }
        let o = host.split(separator: ".").compactMap { UInt8($0) }
        guard o.count == 4 else { return false }
        return o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1]))
            || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254)
    }

    static func stats(_ peers: [FipsNodeStatus.Peer], droplet: String?, publicNpubs: Set<String>) -> [Way: WayStats] {
        var out: [Way: WayStats] = [:]
        for p in peers {
            guard let way = classify(p, droplet: droplet, publicNpubs: publicNpubs) else { continue }
            var s = out[way] ?? WayStats()
            s.peers += 1
            let up = p.connectivity == nil || p.connectivity == "connected"
            if up {
                s.linked += 1
                if let r = p.mmp?.srttMs { s.bestRTTms = min(s.bestRTTms ?? r, r) }
            }
            s.bytesSent += p.stats?.bytesSent ?? 0
            s.bytesRecv += p.stats?.bytesRecv ?? 0
            out[way] = s
        }
        return out
    }

    /// How many peers the config lists per internet way (LAN and Bluetooth
    /// peers are found, not listed).
    @MainActor static func configured(_ yaml: String, droplet: String?, publicNpubs: Set<String>) -> [Way: Int] {
        var out: [Way: Int] = [:]
        for p in ConfigStore(yaml: yaml).peers {
            let way: Way = p.npub == droplet ? .droplet : publicNpubs.contains(p.npub) ? .publicNodes : .manual
            out[way, default: 0] += 1
        }
        return out
    }

    /// The internet rows: the droplet only for a config that lists it (not a
    /// default peer since v7).
    static func internet(configured: [Way: Int]) -> [Way] {
        (configured[.droplet] ?? 0) > 0 ? [.publicNodes, .droplet, .manual] : [.publicNodes, .manual]
    }

    /// The line under a row.
    static func line(_ way: Way, on: Bool, nodeRunning: Bool, stats: WayStats?, configured: Int?) -> String {
        if !on { return way.hint }
        if !nodeRunning { return "On. Turn the node on to use it." }
        if let configured, configured == 0, stats?.peers ?? 0 == 0 {
            return way == .manual ? "None added yet." : "Not in your config."
        }
        guard let s = stats, s.peers > 0 else {
            switch way {
            case .lan, .bluetooth: return "On, looking…"
            default: return "Dialing…"
            }
        }
        var parts = [s.linked == 1 ? "1 linked" : "\(s.linked) linked"]
        if s.peers > s.linked { parts[0] += " of \(s.peers)" }
        if let r = s.bestRTTms { parts.append(r < 10 ? String(format: "%.1f ms", r) : String(format: "%.0f ms", r)) }
        if s.bytesSent + s.bytesRecv > 0 {
            parts.append("↑ \(Format.bytes(s.bytesSent))  ↓ \(Format.bytes(s.bytesRecv))")
        }
        return parts.joined(separator: " · ")
    }
}

/// Polls the engine every 2 s while the screen is open.
@MainActor
@Observable
final class WaysModel {
    private(set) var running = false
    private(set) var stats: [Way: WayStats] = [:]
    @ObservationIgnored private let source: StatusSource
    @ObservationIgnored private var poll: Task<Void, Never>?

    init(source: StatusSource) { self.source = source }

    func start() {
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stop() { poll?.cancel(); poll = nil }

    func refresh() async {
        guard let data = try? await source.nodeStatusJSON(),
              let node = try? StatusParser.nodeStatus(data), node.running else {
            running = false; stats = [:]; return
        }
        running = true
        guard let peersData = try? await source.control(StatusSourceCommand.peers),
              let peers = try? StatusParser.peers(peersData) else { return }
        stats = Ways.stats(peers, droplet: PublicNodes.middle?.npub,
                           publicNpubs: Set(PublicBootstrap.recommended.map(\.npub)))
    }
}
