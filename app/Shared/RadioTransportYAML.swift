import Foundation
import Yams
import FipsNodeNearby

/// Adds the non-accepting `radio` UDP instance (`RadioTransport`) to the
/// node YAML. The tunnel calls it at start, so the user's saved config never
/// shows it and an install that never touched Bluetooth runs the same as
/// before plus one socket that never accepts a stranger (see RadioTransport).
///
/// - A single unnamed `udp:` instance becomes named `main` (its fields kept
///   as they are) next to `radio`. Peer addresses say `transport: udp`, which
///   still means "any UDP instance whose family fits": the droplet's IPv4
///   address picks `main` (0.0.0.0) by family.
/// - Named instances get `radio` added, unless the user already has one.
/// - No `transports.udp` at all, or YAML we can't read: unchanged (the lane
///   then reports that the node has no radio port).
enum RadioTransportYAML {
    static let radioBlock = """
        bind_addr: "\(RadioTransport.bindAddr)"
        mtu: \(RadioTransport.mtu)
        accept_connections: \(RadioTransport.acceptConnections)
        advertise_on_nostr: false
        public: false
        """

    static func inject(_ yaml: String) -> String {
        guard let root = (try? Yams.compose(yaml: yaml)) ?? nil,
              case .mapping(var rootMap) = root,
              let transports = rootMap["transports"], case .mapping(var t) = transports,
              let udp = t["udp"], case .mapping(let u) = udp,
              let radio = (try? Yams.compose(yaml: radioBlock)) ?? nil
        else { return yaml }

        let named = !u.isEmpty && u.allSatisfy { $0.value.mapping != nil }
        var newUDP: Node.Mapping
        if named {
            guard u[RadioTransport.instance] == nil else { return yaml }
            newUDP = u
            newUDP[RadioTransport.instance] = radio
        } else {
            newUDP = [Node(RadioTransport.mainInstance): udp, Node(RadioTransport.instance): radio]
        }
        t["udp"] = .mapping(newUDP)
        rootMap["transports"] = .mapping(t)
        return (try? Yams.serialize(node: .mapping(rootMap))) ?? yaml
    }
}
