import Foundation
import Yams

/// Writes the app's inbound list (`InboundPeers`) into the node YAML as the
/// top-level `inbound_from:` the fipsnode lib reads and takes out
/// (rust/src/config.rs). Done in the tunnel at start, never written back to
/// the user's config. Any `inbound_from:` already there is replaced: the app's
/// list is the only source.
enum InboundYAML {
    static let key = "inbound_from"

    static func inject(_ yaml: String, npubs: [String]) -> String {
        let root = (try? Yams.compose(yaml: yaml)) ?? nil
        var map: Node.Mapping
        switch root {
        case .mapping(let m)?: map = m
        case nil: map = [:]
        default: return yaml  // the lib refuses a non-mapping anyway
        }
        map[Node(key)] = .sequence(Node.Sequence(npubs.map { Node($0, Tag(.str), .doubleQuoted) }))
        return (try? Yams.serialize(node: .mapping(map))) ?? yaml
    }
}
