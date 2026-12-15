import Foundation
import FipsNodeSettings

/// Another app on this phone (Nostr Vault) asks the user to let one of their
/// devices reach this phone through the inbound filter (rust/src/filter.rs):
///
///     fipsnode://trust?npub=<the device's FIPS node npub>&name=iPad&from=Nostr%20Vault
///
/// The link only opens a confirm sheet (TrustSheet). Nothing is written until
/// the user taps Allow, and the bridge port can't write at all, so no app can
/// open the filter by itself (spec: RESEARCH/NV_NEXT_VERSION_WITH_FIPS_NODE_2026_12_11.md
/// §3). Allow adds the npub to `peers:`; the app derives `inbound_from:` from
/// `peers:` (InboundPeers), so both lists hold it from the next start.
///
/// `name` and `from` are whatever the link says. They are shown as such and
/// never trusted: any app or web page can open a `fipsnode://` link.
struct TrustRequest: Identifiable, Equatable {
    var id: String { npub }
    /// The device's FIPS node npub (its mesh key, never an account key), lowercased.
    let npub: String
    /// What the link calls the device, cleaned for display.
    let name: String
    /// What the link says asked, cleaned for display.
    let from: String

    static let scheme = "fipsnode"
    static let maxName = 40
    /// A small trust list keeps the tunnel well under its 50 MB jetsam line
    /// (spec §6 risk 8): every trusted device is also a peer the node dials.
    static let maxTrusted = 32

    enum Refusal: Error, Equatable, LocalizedError {
        case notATrustLink
        case badNpub
        case own
        case publicNode
        case full
        case rules(String)

        var errorDescription: String? {
            switch self {
            case .notATrustLink: "This link isn't a FIPS Node request."
            case .badNpub: "The link's device key isn't valid, so nothing was added."
            case .own: "That's this device's own key, so nothing was added."
            case .publicNode: "That's a public FIPS node. Public nodes never get to open connections to this device."
            case .full: "This device already lets \(TrustRequest.maxTrusted) devices reach it. Remove one on Peers first."
            case let .rules(why): "Nothing was added: \(why)"
            }
        }
    }

    /// `fipsnode://trust?npub=…&name=…&from=…`. The npub's bech32 checksum is
    /// checked, so a mistyped key never becomes a trusted stranger.
    static func parse(_ url: URL) throws -> TrustRequest {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == scheme,
              (c.host ?? c.path).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() == "trust"
        else { throw Refusal.notATrustLink }
        var values: [String: String] = [:]
        for item in c.queryItems ?? [] where values[item.name.lowercased()] == nil {
            values[item.name.lowercased()] = item.value ?? ""
        }
        let raw = (values["npub"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // A bare npub only (PeerLink checks the checksum); a `fips:` peer link
        // with addresses is not a trust request.
        guard raw.lowercased().hasPrefix("npub1"), let link = try? PeerLink.parse(raw) else { throw Refusal.badNpub }
        return TrustRequest(npub: link.npub,
                            name: clean(values["name"]).ifEmpty("Unnamed device"),
                            from: clean(values["from"]).ifEmpty("An app"))
    }

    /// Text from a link, safe to show: no control or direction-changing
    /// characters (which could make one name read as another), spaces
    /// collapsed, at most `maxName` characters.
    static func clean(_ s: String?) -> String {
        guard let s else { return "" }
        let hidden = CharacterSet.controlCharacters
            .union(CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{FEFF}"))
        let kept = String(String.UnicodeScalarView(s.unicodeScalars.filter { !hidden.contains($0) }))
        let words = kept.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(words.prefix(maxName))
    }

    /// What Allow would do to `yaml`, the config the node runs.
    enum Plan: Equatable {
        /// The new config: `yaml` plus this device in `peers:`.
        case add(String)
        /// Already in `peers:` (and not a public node): it can reach this
        /// device already. The entry is left exactly as it is.
        case alreadyTrusted
        case refused(Refusal)
    }

    /// `ownNpub`: this node's npub, nil when the key can't be read.
    @MainActor func plan(yaml: String, ownNpub: String?) -> Plan {
        if npub == ownNpub?.lowercased() { return .refused(.own) }
        if InboundPeers.publicNpubs.contains(npub) { return .refused(.publicNode) }
        let store = ConfigStore(yaml: yaml)
        if store.peers.contains(where: { $0.npub.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == npub }) {
            return .alreadyTrusted
        }
        if InboundPeers.npubs(yaml).count >= Self.maxTrusted { return .refused(.full) }
        // A bare npub, found through Nostr like Settings > Peers > Paste
        // (`via_nostr: true`, `auto_connect`), named as the link names it.
        var peer = Peer(npub: npub)
        peer.alias = name
        peer.viaNostr = true
        store.setPeers(store.peers + [peer])
        let next = store.yaml
        #if os(macOS)
        if let why = MacConfigRules.problem(next) { return .refused(.rules(why)) }
        #else
        if let why = ConfigRules.problem(next) { return .refused(.rules(why)) }
        #endif
        return .add(next)
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
