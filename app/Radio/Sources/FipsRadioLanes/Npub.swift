import Foundation

/// A Nostr public key as bech32 `npub1…` <-> 32 raw x-only bytes.
///
/// Public keys only: this module never holds, derives or asks for a secret
/// key. The node's npub is its MESH key (never an account key), learned from
/// the bridge `hello`; a peer's comes from the BLE pubkey exchange.
public enum Npub {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
    private static let rev: [Int8] = {
        var r = [Int8](repeating: -1, count: 128)
        for (i, c) in charset.enumerated() { r[Int(c)] = Int8(i) }
        return r
    }()

    /// The 32 key bytes, or nil for anything that isn't a valid `npub1` with
    /// a correct checksum.
    public static func decode(_ s: String) -> [UInt8]? {
        let b = Array(s.utf8)
        guard b.count == 63, s.hasPrefix("npub1") else { return nil }
        var data: [UInt8] = []
        for c in b.dropFirst(5) {
            guard c < 128, rev[Int(c)] >= 0 else { return nil }
            data.append(UInt8(rev[Int(c)]))
        }
        guard polymod(hrpExpand("npub") + data) == 1 else { return nil }
        guard let out = convertBits(Array(data.dropLast(6)), from: 5, to: 8, pad: false), out.count == 32 else { return nil }
        return out
    }

    /// `npub1…` for 32 key bytes, or nil for any other length.
    public static func encode(_ key: [UInt8]) -> String? {
        guard key.count == 32, let five = convertBits(key, from: 8, to: 5, pad: true) else { return nil }
        let hrp = hrpExpand("npub")
        let pm = polymod(hrp + five + [0, 0, 0, 0, 0, 0]) ^ 1
        let check = (0..<6).map { UInt8((pm >> (5 * (5 - $0))) & 31) }
        return "npub1" + String(decoding: (five + check).map { charset[Int($0)] }, as: UTF8.self)
    }

    private static func hrpExpand(_ hrp: String) -> [UInt8] {
        let h = Array(hrp.utf8)
        return h.map { $0 >> 5 } + [0] + h.map { $0 & 31 }
    }

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        let gen: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        var chk: UInt32 = 1
        for v in values {
            let top = chk >> 25
            chk = (chk & 0x1ffffff) << 5 ^ UInt32(v)
            for i in 0..<5 where (top >> i) & 1 == 1 { chk ^= gen[i] }
        }
        return chk
    }

    private static func convertBits(_ data: [UInt8], from: Int, to: Int, pad: Bool) -> [UInt8]? {
        var acc = 0, bits = 0
        var out: [UInt8] = []
        let maxv = (1 << to) - 1
        for v in data {
            guard Int(v) >> from == 0 else { return nil }
            acc = (acc << from) | Int(v)
            bits += from
            while bits >= to {
                bits -= to
                out.append(UInt8((acc >> bits) & maxv))
            }
        }
        if pad {
            if bits > 0 { out.append(UInt8((acc << (to - bits)) & maxv)) }
        } else if bits >= from || ((acc << (to - bits)) & maxv) != 0 {
            return nil
        }
        return out
    }
}
