import Foundation

/// App -> tunnel: `{"nearby": {"set": true|false}}` (AWDL), `{"nearby":
/// {"lan": true|false}}` (the LAN lane), or `{"nearby": {}}` to read. Its own top-level key, so the tunnel's TunnelRequest never
/// mistakes it (and NearbyService.handle never takes a TunnelRequest).
public struct NearbyRequest: Codable, Equatable {
    public struct Body: Codable, Equatable {
        public var set: Bool?
        public var lan: Bool?
        public init(set: Bool? = nil, lan: Bool? = nil) { self.set = set; self.lan = lan }
    }
    public var nearby: Body
    public init(set: Bool? = nil, lan: Bool? = nil) { nearby = Body(set: set, lan: lan) }

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    static func decode(_ data: Data) -> NearbyRequest? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              o.keys.count == 1, o["nearby"] != nil else { return nil }
        return try? JSONDecoder().decode(NearbyRequest.self, from: data)
    }
}

/// Tunnel -> app.
public struct NearbyReply: Codable, Equatable, Sendable {
    /// AWDL's switch.
    public var enabled: Bool
    /// The LAN lane's switch (on unless turned off).
    public var lan: Bool
    public var state: NearbyState
    public var peers: [NearbyPeer]

    public init(enabled: Bool, lan: Bool = false, state: NearbyState, peers: [NearbyPeer]) {
        self.enabled = enabled; self.lan = lan; self.state = state; self.peers = peers
    }

    /// A reply from a tunnel built before the LAN switch has no `lan`: it had
    /// no LAN-only mode, so that reads as off.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        lan = try c.decodeIfPresent(Bool.self, forKey: .lan) ?? false
        state = try c.decode(NearbyState.self, forKey: .state)
        peers = try c.decode([NearbyPeer].self, forKey: .peers)
    }

    /// Either lane is on.
    public var active: Bool { enabled || lan }

    /// Always under the switch (Logen's line).
    public static let caption = "Nearby devices can see this device is here."

    /// What it is doing, under the caption; nil while off.
    public var statusLine: String? {
        guard active else { return nil }
        switch state {
        case .off, .waitingForNode: return "Turn the node on to look for phones."
        case .looking:
            if peers.isEmpty { return "Looking for phones nearby…" }
            let linked = peers.filter(\.linked).count
            let seen = peers.count == 1 ? "1 phone nearby" : "\(peers.count) phones nearby"
            return linked == 0 ? "\(seen), linking…" : "\(seen), \(linked) linked"
        }
    }
}
