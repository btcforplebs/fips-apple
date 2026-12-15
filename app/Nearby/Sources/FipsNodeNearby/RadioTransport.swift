import Foundation

/// The node's UDP instance for radio lanes (app/Radio, Bluetooth LE).
///
/// Bound `[::]:0`. It can't be `[::1]`: the engine refuses a loopback-bound
/// UDP instance whenever any peer has a non-loopback address (config/mod.rs,
/// "cannot reach external peers"). The engine never sets IPV6_V6ONLY and
/// Darwin defaults it off, so the socket is DUAL-STACK and listens on every
/// interface (Tron M1). So it never accepts: `accept_connections: false`.
/// The node only ever DIALS a radio relay `[::1]:<port>` (`udp/radio`);
/// strangers' handshakes to it are refused, rekeys from established peers
/// still pass. Not advertised on Nostr, not public; with no accepting
/// instance it can't be picked for mDNS either. Dials to numeric IPv4 peers
/// (the droplet) pick `main` by family. MTU
/// 1400: the engine's receive buffer is mtu + 100 on iOS, which takes the
/// 1500-byte packets Android's BLE radio may send (sits-android/Myco
/// `MESH_MTU_CAP`). The tunnel adds it to the YAML at start
/// (`RadioTransportYAML` in app/Shared); the user's config never shows it.
public enum RadioTransport {
    public static let instance = "radio"
    public static let bindAddr = "[::]:0"
    public static let mtu = 1400
    /// Strangers never get a link on this socket.
    public static let acceptConnections = false
    /// Name the main instance gets when the YAML had a single unnamed one.
    public static let mainInstance = "main"
}
