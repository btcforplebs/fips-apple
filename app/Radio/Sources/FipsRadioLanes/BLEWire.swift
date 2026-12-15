import Foundation
import CryptoKit

/// The FIPS BLE wire, as upstream FIPS (`src/transport/ble/{mod,psm}.rs`) and
/// Myco's Android `BleRadio` speak it. Pure: no CoreBluetooth here.
///
/// - Advert: the FIPS service UUID, plus the listener's L2CAP PSM as Service
///   Data under the 16-bit UUID 0x9C90, two bytes little-endian.
/// - iOS cannot advertise Service Data, so an iPhone serves its PSM on a
///   readable GATT characteristic instead (Arjen's fips `feat/macos-ble`
///   UUID). Android does not read it yet, so Android can't dial an iPhone.
/// - Channel: L2CAP CoC, no pairing (Noise is the security layer).
/// - First 33 bytes each way: `[0x00][x-only pubkey:32]`, then FMP packets
///   back to back with no extra framing.
public enum BLEWire {
    public static let serviceUUID = "9C90B790-2CC5-42C0-9F87-C9CC40648F4C"
    /// Service-data key for the PSM (`psm.rs` PSM_SERVICE_DATA_UUID16).
    public static let psmServiceDataUUID16 = "9C90"
    /// Readable GATT characteristic carrying the PSM, 2 bytes LE (iOS carrier).
    public static let psmCharacteristicUUID = "ABDD3056-28FA-441D-A470-55A75A52553A"

    /// The PSM in a Service Data value: the first two bytes, little-endian.
    /// Trailing bytes are ignored (the value may grow); zero is not a PSM.
    public static func decodePSM(_ d: Data?) -> UInt16? {
        guard let d, d.count >= 2 else { return nil }
        let b = [UInt8](d.prefix(2))
        let psm = UInt16(b[0]) | UInt16(b[1]) << 8
        return psm == 0 ? nil : psm
    }

    public static func encodePSM(_ psm: UInt16) -> Data { Data([UInt8(psm & 0xff), UInt8(psm >> 8)]) }

    // MARK: pubkey exchange (upstream PUBKEY_EXCHANGE_*)

    public static let exchangePrefix: UInt8 = 0x00
    public static let exchangeSize = 33
    public static let exchangeTimeout: TimeInterval = 5

    public static func exchangeMessage(pubkey: [UInt8]) -> Data? {
        guard pubkey.count == 32 else { return nil }
        return Data([exchangePrefix] + pubkey)
    }

    /// The peer's 32-byte key from its 33-byte exchange message, or nil.
    /// An all-zero key is refused (no such point); the engine's Noise
    /// handshake is the real check on everything else.
    public static func parseExchange(_ d: Data) -> [UInt8]? {
        guard d.count == exchangeSize, d.first == exchangePrefix else { return nil }
        let key = [UInt8](d.dropFirst())
        guard key.contains(where: { $0 != 0 }) else { return nil }
        return key
    }

    // MARK: node address and the double-dial rule

    /// FIPS node address: the first 16 bytes of SHA-256(x-only pubkey).
    public static func nodeAddr(_ pubkey: [UInt8]) -> [UInt8] {
        Array(SHA256.hash(data: pubkey).prefix(16))
    }

    /// Upstream's cross-probe rule: when both sides dial, the OUTBOUND link
    /// of the side with the smaller node address survives. True when a link
    /// we dialed (`outbound`) should win over one the peer dialed.
    public static func keepOutbound(ours: [UInt8], theirs: [UInt8]) -> Bool {
        nodeAddr(ours).lexicographicallyPrecedes(nodeAddr(theirs))
    }
}

/// Splits an L2CAP byte stream into whole FMP packets (upstream
/// `transport/framing.rs` read_fmp_packet). Packets carry their own length in
/// a 4-byte prefix `[ver<<4 | phase][flags][payload_len u16 LE]`:
/// msg1 is 114 bytes, msg2 69, an established packet `payload_len + 32`.
public struct FMPDeframer {
    public enum Failure: Error, Equatable {
        case unknownVersion(UInt8)
        case unknownPhase(UInt8)
        case handshakeSize(phase: UInt8, got: UInt16)
        case tooLarge(UInt16)
    }

    static let version: UInt8 = 0
    static let prefixSize = 4
    static let msg1Size = 114
    static let msg2Size = 69
    /// Established: 16-byte header (incl. prefix) + payload + 16-byte tag.
    static let establishedOverhead = 32

    /// Largest packet accepted. Matches the radio UDP instance's receive
    /// buffer (mtu 1400 + 100) and Android's 1500 cap.
    public let maxPacket: Int
    private var buf = Data()

    public init(maxPacket: Int = 1500) { self.maxPacket = maxPacket }

    /// Appends stream bytes; returns every packet now complete, in order.
    /// A Failure means the stream is no longer framed: close the channel
    /// (upstream does the same).
    public mutating func push(_ bytes: Data) throws -> [Data] {
        buf.append(bytes)
        var out: [Data] = []
        while buf.count >= Self.prefixSize {
            let s = buf.startIndex
            let first = buf[s]
            let ver = first >> 4, phase = first & 0x0f
            guard ver == Self.version else { throw Failure.unknownVersion(ver) }
            let len = UInt16(buf[s + 2]) | UInt16(buf[s + 3]) << 8
            let total: Int
            switch phase {
            case 0:
                total = Int(len) + Self.establishedOverhead
                guard total <= maxPacket else { throw Failure.tooLarge(len) }
            case 1:
                guard Int(len) == Self.msg1Size - Self.prefixSize else { throw Failure.handshakeSize(phase: 1, got: len) }
                total = Self.msg1Size
            case 2:
                guard Int(len) == Self.msg2Size - Self.prefixSize else { throw Failure.handshakeSize(phase: 2, got: len) }
                total = Self.msg2Size
            default:
                throw Failure.unknownPhase(phase)
            }
            guard buf.count >= total else { break }
            out.append(Data(buf.prefix(total)))
            buf = Data(buf.dropFirst(total))
        }
        return out
    }

    public var buffered: Int { buf.count }
}
