import Foundation

/// The public FIPS nodes a phone links to from its first start, beside the
/// droplet, so it reaches the same backbone as fips-android.
///
/// A port of Origami74/fips-android `rust/src/bootstrap.rs` (5c5eda0, MIT):
/// join.fips.network's recommended nodes (the FIPS project's test nodes;
/// `-next` nodes speak another protocol version and are left out). Each phone
/// takes [`pick`] two of them: one that offers TCP, and one other, both chosen
/// from an FNV-1a hash of the node's own npub, so phones spread over the nodes
/// and one phone always picks the same two. Same inputs, same picks as Android.
///
/// The addresses are not shipped: the node dials each with `via_nostr`, reading
/// its signed advert (kind 37195, `d` = `fips-overlay-v1`) at dial time, so a
/// node that moves keeps working. Only UDP: the phone has no TCP transport, so
/// an advert's TCP 443 endpoint is never used. Reading an advert posts nothing.
///
/// Those adverts live on `wss://offchain.pub` (checked 12-10: 7 of 7 there,
/// none on primal or btcforplebs), so the starter lists it as an advert relay.
enum PublicBootstrap {
    struct Recommended: Equatable {
        let name: String
        let npub: String
        /// Its advert offered TCP beside UDP when the list was made. Only used
        /// to choose, the same as Android.
        let tcp: Bool
    }

    static let pickCount = 2

    /// Where the recommended nodes' adverts are (and the engine's default
    /// besides damus and nos.lol, which this app never uses).
    static let advertRelay = "wss://offchain.pub"

    /// join.fips.network's recommended nodes, as of 2026-12-09 (Android's list).
    static let recommended: [Recommended] = [
        .init(name: "test-us01", npub: "npub1qmc3cvfz0yu2hx96nq3gp55zdan2qclealn7xshgr448d3nh6lks7zel98", tcp: false),
        .init(name: "test-us02", npub: "npub10yffd020a4ag8zcy75f9pruq3rnghvvhd5hphl9s62zgp35s560qrksp9u", tcp: true),
        .init(name: "test-us03", npub: "npub136yqae6na688fs75g95ppps3lxe07fvxefj77938zf47uhm6074sxw8ctm", tcp: true),
        .init(name: "test-us04", npub: "npub1gd7ye2qp2lphhzx75fynnjzaxx4dqanddecet0wtt5ss5ek8h9ps62wdkf", tcp: false),
        .init(name: "test-de01", npub: "npub1260n42s06vzc7796w0fh3ny7zcpw6tlk4gq3940gmfrzl5c9pv2s3657q8", tcp: false),
        .init(name: "test-es01", npub: "npub17lpmzulpc98d8ff727k6e98atxn3phzupzsqqwe54ytduym747ws4tw5zm", tcp: false),
        .init(name: "test-uk01", npub: "npub1u0z26dc4qeneu5rvwvmpfhtwh3522ed6rlgxr9jarrfnjrc6ew4qxjysrs", tcp: false),
    ]

    /// The two nodes for the node with `ownNpub`: one that offers TCP, then
    /// one of the others. Bit for bit Android's `pick`.
    static func pick(ownNpub: String) -> [Recommended] {
        let seed = fnv1a(Array(ownNpub.utf8))
        let withTCP = recommended.filter(\.tcp)
        var chosen: [Recommended] = []
        if !withTCP.isEmpty {
            chosen.append(withTCP[Int(seed % UInt64(withTCP.count))])
        }
        let rest = recommended.filter { r in !chosen.contains { $0.npub == r.npub } }
        var i = UInt64(seed >> 32)
        while chosen.count < pickCount, !rest.isEmpty {
            let next = rest[Int(i % UInt64(rest.count))]
            if !chosen.contains(where: { $0.npub == next.npub }) { chosen.append(next) }
            i &+= 1
        }
        return chosen
    }

    /// FNV-1a 64, stable everywhere (Android's choice too).
    static func fnv1a(_ bytes: [UInt8]) -> UInt64 {
        bytes.reduce(0xcbf2_9ce4_8422_2325) { h, b in (h ^ UInt64(b)) &* 0x0100_0000_01b3 }
    }

    /// The YAML peer entries for `ownNpub`'s picks, indented to sit under
    /// `peers:` in a starter.
    static func peersYAML(ownNpub: String) -> String {
        pick(ownNpub: ownNpub).map { r in
            """
              - npub: "\(r.npub)"
                alias: "FIPS \(r.name) (join.fips.network)"
                connect_policy: auto_connect
                via_nostr: true

            """
        }.joined()
    }
}
