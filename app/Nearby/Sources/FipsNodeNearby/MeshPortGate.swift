import Foundation
import Darwin

/// The Mac's gate on `listen` (Tod 12-12, Logen FIPS-MAIN f14d9814 "mac
/// should act like phone does"): only a port served by a FIPS-aware app may
/// open to the mesh.
///
/// On an iPhone the sandbox already does this: no other program on the phone
/// serves a port, so a port an app listens on is that app's. A Mac runs
/// servers that never meant to face the mesh: AirPlay Receiver holds
/// `[::]:7000` and `[::]:5000`, dev servers hold `[::]:3000`. Any local
/// process can reach 127.0.0.1:4240 and name any app, so the request itself
/// proves nothing. What the bridge *can* see is who holds the port:
///
/// - a socket bound to every IPv6 address (`[::]:port`) would get the mesh's
///   packets too. That is someone else's server: **refused**. Seen as
///   `bind([::1]:port)` failing with EADDRINUSE (a wildcard holder blocks a
///   specific bind; checked on this Mac 12-12 for TCP and UDP, with and
///   without SO_REUSEADDR / SO_REUSEPORT on the holder);
/// - a socket bound to the node's own mesh address (`fd…:port`, `status`'s
///   `address`) chose the mesh: that is a FIPS-aware app. **Allowed**, and it
///   is required: `bind([mesh]:port)` must fail with EADDRINUSE for TCP or
///   UDP. With nothing there, a server started later on `[::]` would be open;
/// - IPv4-only holders (`0.0.0.0:port`) never see the mesh (it is IPv6).
///
/// The probes bind and close at once, never listen, and use no reuse
/// options, so they can't take a port from anyone or receive a packet. A
/// probe that fails any other way refuses (fails closed). `held` ports are
/// checked again every `recheckEvery` seconds: when the app's socket is gone,
/// or a wildcard server has appeared, the port is closed again.
///
/// Side effect, on purpose: a server bound to `[::1]:port` only (loopback)
/// also blocks a listen on that port; pick another port.
public enum MeshPortGate {
    public static let recheckEvery: TimeInterval = 2
    /// The specific address a wildcard holder shows on.
    public static let probeAddress = "::1"

    public enum Probe: Equatable {
        case free
        case inUse
        case failed(Int32)
    }

    /// Why `port` may not be listened, or nil. `bind` probes one address and
    /// socket type (`SOCK_STREAM`, `SOCK_DGRAM`); tests fake it.
    public static func refusal(port: UInt16, mesh: String?, probe probeAddress: String = MeshPortGate.probeAddress,
                               bind: (String, UInt16, Int32) -> Probe = MeshPortGate.bind) -> String? {
        guard let mesh, !mesh.isEmpty else { return "the node has no mesh address yet" }
        let types: [(Int32, String)] = [(SOCK_STREAM, "TCP"), (SOCK_DGRAM, "UDP")]
        var served = false
        for (type, name) in types {
            switch bind(probeAddress, port, type) {
            case .free: break
            case .inUse:
                return "\(name) port \(port) is open on every address of this Mac (another program, such as AirPlay): bind your listener to the node's mesh address \(mesh)"
            case let .failed(e):
                return "can't check \(name) port \(port) (errno \(e))"
            }
            switch bind(mesh, port, type) {
            case .free: break
            case .inUse: served = true
            case let .failed(e):
                return "can't check \(name) port \(port) on \(mesh) (errno \(e))"
            }
        }
        return served ? nil : "nothing serves port \(port) on the node's mesh address \(mesh): bind your listener there first, then listen"
    }

    /// One probe: an IPv6 socket of `type` bound to `[address]:port` and
    /// closed at once.
    public static func bind(_ address: String, _ port: UInt16, _ type: Int32) -> Probe {
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        a.sin6_port = port.bigEndian
        guard inet_pton(AF_INET6, address, &a.sin6_addr) == 1 else { return .failed(EINVAL) }
        let s = socket(AF_INET6, type, 0)
        guard s >= 0 else { return .failed(errno) }
        defer { close(s) }
        var one: Int32 = 1
        _ = setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        if rc == 0 { return .free }
        return errno == EADDRINUSE ? .inUse : .failed(errno)
    }
}
