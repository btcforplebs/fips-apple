import Foundation

/// What the menu bar panel says about peers, from a `show_peers` answer.
enum MenuBarText {
    /// Direct peers in a `show_peers` reply (`{"peers":[...]}`), or nil when
    /// the reply is not that shape.
    static func peerCount(_ showPeers: Data) -> Int? {
        guard let o = try? JSONSerialization.jsonObject(with: showPeers) as? [String: Any],
              let peers = o["peers"] as? [Any] else { return nil }
        return peers.count
    }

    static func peers(_ count: Int?) -> String {
        switch count {
        case nil: return "Peers: checking…"
        case 0?: return "No peers yet"
        case 1?: return "1 peer"
        case let n?: return "\(n) peers"
        }
    }
}
