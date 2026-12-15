import Foundation

/// The bridge's `listen` / `unlisten` table (pure, tested): which ports apps
/// on this device serve to the mesh, and which app asked for each. The
/// inbound filter (`rust/src/filter.rs`) admits new TCP and UDP flows to these
/// ports from **any** mesh source; the app that listens decides who it
/// serves, the way fips-android's `org.fips.client` `listen(port)` works.
/// Every other port keeps the `peers:` / `inbound_from:` rule.
///
/// Same rules as Android's share hub (`ShareConfig::default()`): ports
/// 1024–16383 (below Darwin's ephemeral range, which apps dial from, so
/// a listen can never open a port an app's own outbound flow is using), plus
/// exactly port 80, the one port every Nostr Vault build serves its vault on
/// over the mesh (NV `FipsNodeRouteLogic.meshPort`); no other port below 1024. At
/// most `maxPerApp` per app, a port another app holds is refused. One
/// difference: Android keys a listen on the client's pipe, which the OS
/// vouches for; here it is the request's `"app"` name, which nothing checks,
/// so `maxTotal` caps the whole table too.
///
/// The table lives in the tunnel and is empty at each tunnel start: an app
/// listens again after a restart (`status`'s `uptime_s` dropping tells it).
public struct BridgeListens: Equatable {
    public static let ports: ClosedRange<UInt16> = 1024...16383
    /// Ports below `ports` a listen may still take: Nostr Vault's mesh port.
    public static let extraPorts: Set<UInt16> = [80]

    public static func allowed(_ port: UInt16) -> Bool {
        ports.contains(port) || extraPorts.contains(port)
    }
    public static let maxPerApp = 8
    public static let maxTotal = 32

    public enum Verdict: Equatable {
        /// Listening (newly, or already this app's).
        case listening(changed: Bool)
        /// Android's error kinds: `permission_denied`, `addr_in_use`, `out_of_memory`.
        case refused(error: String, message: String)
    }

    /// Port -> the app that listens on it ("" for an unnamed app).
    public private(set) var holders: [UInt16: String] = [:]

    public init() {}

    /// The listened ports, sorted: what the firewall gets.
    public var listened: [UInt16] { holders.keys.sorted() }

    public mutating func listen(port: UInt16, app: String) -> Verdict {
        guard Self.allowed(port) else {
            return .refused(error: "permission_denied",
                            message: "port \(port) is outside the listen range 80, \(Self.ports.lowerBound)-\(Self.ports.upperBound)")
        }
        if let holder = holders[port] {
            return holder == app ? .listening(changed: false)
                                 : .refused(error: "addr_in_use", message: "port \(port) is taken")
        }
        guard holders.values.filter({ $0 == app }).count < Self.maxPerApp else {
            return .refused(error: "out_of_memory", message: "at most \(Self.maxPerApp) listen ports per app")
        }
        guard holders.count < Self.maxTotal else {
            return .refused(error: "out_of_memory", message: "at most \(Self.maxTotal) listen ports on this node")
        }
        holders[port] = app
        return .listening(changed: true)
    }

    /// Whether the table changed. Only the app that listens can unlisten; the
    /// reply is `unlistened` either way, as on Android.
    @discardableResult
    public mutating func unlisten(port: UInt16, app: String) -> Bool {
        guard holders[port] == app else { return false }
        holders[port] = nil
        return true
    }

    public mutating func reset() { holders = [:] }
}
