import XCTest
import Darwin
@testable import FipsNodeNearby

/// The Mac's listen gate (MeshPortGate): only a port served on the node's
/// mesh address opens; a server on every address (AirPlay's [::]:7000) never.
final class MeshPortGateTests: XCTestCase {
    typealias P = MeshPortGate.Probe
    let mesh = "fd32:e277:b1dd:910d:d685:3c5:5f76:8efc"

    /// A fake bind: what each (address, type) answers.
    func fake(_ m: [String: P]) -> (String, UInt16, Int32) -> P {
        { addr, _, type in m["\(addr)/\(type == SOCK_STREAM ? "tcp" : "udp")"] ?? .free }
    }

    func testRules() {
        // A FIPS-aware app on the mesh address (TCP): allowed.
        XCTAssertNil(MeshPortGate.refusal(port: 8080, mesh: mesh, bind: fake(["\(mesh)/tcp": .inUse])))
        XCTAssertNil(MeshPortGate.refusal(port: 8080, mesh: mesh, bind: fake(["\(mesh)/udp": .inUse])))
        // AirPlay: every address. Refused even when the mesh address is busy too.
        let air = MeshPortGate.refusal(port: 7000, mesh: mesh, bind: fake(["::1/tcp": .inUse, "\(mesh)/tcp": .inUse]))
        XCTAssertTrue(air?.contains("every address") ?? false, air ?? "nil")
        XCTAssertNotNil(MeshPortGate.refusal(port: 7000, mesh: mesh, bind: fake(["::1/udp": .inUse, "\(mesh)/tcp": .inUse])),
                        "a UDP server on every address also refuses: the filter opens both")
        // Nothing serves it yet: a later [::] server would be open, so no.
        let none = MeshPortGate.refusal(port: 8080, mesh: mesh, bind: fake([:]))
        XCTAssertTrue(none?.contains("nothing serves") ?? false, none ?? "nil")
        // Any other probe error fails closed; so does no mesh address.
        XCTAssertNotNil(MeshPortGate.refusal(port: 8080, mesh: mesh, bind: fake(["::1/tcp": .failed(EPERM), "\(mesh)/tcp": .inUse])))
        XCTAssertNotNil(MeshPortGate.refusal(port: 8080, mesh: mesh, bind: fake(["\(mesh)/tcp": .failed(EADDRNOTAVAIL)])))
        XCTAssertNotNil(MeshPortGate.refusal(port: 8080, mesh: nil, bind: fake(["\(mesh)/tcp": .inUse])))
        XCTAssertNotNil(MeshPortGate.refusal(port: 8080, mesh: "", bind: fake(["\(mesh)/tcp": .inUse])))
    }

    // MARK: real sockets

    /// A non-loopback, non-link-local IPv6 address on this machine, standing
    /// in for the tunnel's fd… address.
    func localV6() throws -> String {
        var ifs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifs) == 0, let first = ifs else { throw XCTSkip("no getifaddrs") }
        defer { freeifaddrs(ifs) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let a = p.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET6) else { continue }
            var sin6 = a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(buf.count))
            let s = String(cString: buf)
            if s != "::1", !s.lowercased().hasPrefix("fe80") { return s }
        }
        throw XCTSkip("no global or ULA IPv6 address here")
    }

    /// A socket held on `[addr]:port` (family by the address), listening for TCP.
    func hold(_ addr: String, _ type: Int32, port: UInt16 = 0, v6only: Bool = false, reuse: Bool = false) throws -> (Int32, UInt16) {
        let v4 = addr.contains(".")
        let s = socket(v4 ? AF_INET : AF_INET6, type, 0)
        var one: Int32 = 1, zero: Int32 = 0
        if reuse {
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, 4); setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, 4)
        }
        var rc: Int32
        if v4 {
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian; inet_pton(AF_INET, addr, &a.sin_addr)
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        } else {
            var v6o: Int32 = v6only ? one : zero
            setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &v6o, 4)
            var a = sockaddr_in6(); a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = port.bigEndian; inet_pton(AF_INET6, addr, &a.sin6_addr)
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        }
        guard rc == 0 else { close(s); throw XCTSkip("bind \(addr) errno \(errno)") }
        if type == SOCK_STREAM { Darwin.listen(s, 1) }
        var out = sockaddr_storage(); var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &out) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) } }
        let p = withUnsafePointer(to: &out) { ptr -> UInt16 in
            v4 ? ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
               : ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
        }
        return (s, p)
    }

    func testRealSockets() throws {
        let me = try localV6()
        for type in [SOCK_STREAM, SOCK_DGRAM] {
            for reuse in [false, true] {
                // A server on every IPv6 address (dual stack, like AirPlay; and v6-only): refused.
                for v6only in [false, true] {
                    let (w, wp) = try hold("::", type, v6only: v6only, reuse: reuse); defer { close(w) }
                    XCTAssertTrue(MeshPortGate.refusal(port: wp, mesh: me)?.contains("every address") ?? false,
                                  "type \(type) reuse \(reuse) v6only \(v6only)")
                }
                // A FIPS-aware server on the mesh address only: allowed.
                let (m, mp) = try hold(me, type, reuse: reuse); defer { close(m) }
                XCTAssertNil(MeshPortGate.refusal(port: mp, mesh: me), "type \(type) reuse \(reuse)")
                // IPv4 only never sees the mesh, but serves nothing there either.
                let (v4, v4p) = try hold("0.0.0.0", type, reuse: reuse); defer { close(v4) }
                XCTAssertTrue(MeshPortGate.refusal(port: v4p, mesh: me)?.contains("nothing serves") ?? false)
            }
        }
        // Once the app's socket closes, the port fails again.
        let (m, mp) = try hold(me, SOCK_STREAM)
        XCTAssertNil(MeshPortGate.refusal(port: mp, mesh: me))
        close(m)
        XCTAssertNotNil(MeshPortGate.refusal(port: mp, mesh: me))
    }

    /// The probes never take the port from the app that serves it.
    func testProbeLeavesThePort() throws {
        let me = try localV6()
        let (m, mp) = try hold(me, SOCK_STREAM)
        close(m)
        _ = MeshPortGate.refusal(port: mp, mesh: me)
        let (again, _) = try hold(me, SOCK_STREAM, port: mp)
        close(again)
    }
}

/// The gate in the bridge service: refusals, and the recheck closing a port.
final class BridgeListenGateServiceTests: XCTestCase {
    final class Gate: @unchecked Sendable {
        let lock = NSLock()
        var refuse: [UInt16: String] = [:]
        var pushes: [[UInt16]] = []
        func check(_ p: UInt16) -> String? { lock.withLock { refuse[p] } }
    }

    func make(port: UInt16, gate: Gate) -> BridgeControlService {
        let node = NearbyNode(
            statusJSON: { Data(#"{"running":true}"#.utf8) },
            control: { _, _, _ in (-1, "") },
            setListenPorts: { ports in gate.lock.withLock { gate.pushes.append(ports) }; return 0 })
        return BridgeControlService(node: node, port: port, contractOnly: true, listenGate: gate.check)
    }

    func testMacGate() throws {
        let gate = Gate()
        gate.refuse[7000] = "TCP port 7000 is open on every address of this Mac"
        let svc = make(port: 44264, gate: gate)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let nv = BridgeClient(port: 44264, timeout: 2, app: "Nostr Vault")

        XCTAssertThrowsError(try nv.listen(7000)) {
            let r = $0 as? BridgeClient.Refused
            XCTAssertEqual(r?.error, "permission_denied")
            XCTAssertTrue(r?.message.contains("every address") ?? false)
        }
        XCTAssertEqual(svc.listenedPorts(), [])
        XCTAssertEqual(gate.lock.withLock { gate.pushes.count }, 0, "a refusal pushes nothing")

        try nv.listen(8080)
        XCTAssertEqual(svc.listenedPorts(), [8080])
        XCTAssertThrowsError(try nv.listen(443)) { XCTAssertEqual(($0 as? BridgeClient.Refused)?.error, "permission_denied") }

        // Still contract-only otherwise: hello gets no reply on the Mac.
        XCTAssertThrowsError(try BridgeClient(port: 44264, timeout: 0.5).ask(#"{"v":1,"op":"hello"}"#))

        // The app's socket goes away: the recheck closes the port.
        gate.lock.withLock { gate.refuse[8080] = "nothing serves port 8080" }
        svc.recheckNow()
        XCTAssertEqual(svc.listenedPorts(), [])
        XCTAssertEqual(gate.lock.withLock { gate.pushes.last }, [])
        try nv.unlisten(8080) // answers unlistened, changes nothing
    }

    /// The timer does it by itself too.
    func testRecheckTimer() throws {
        let gate = Gate()
        let svc = make(port: 44265, gate: gate)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        try BridgeClient(port: 44265, timeout: 2, app: "NV").listen(9000)
        gate.lock.withLock { gate.refuse[9000] = "gone" }
        Thread.sleep(forTimeInterval: MeshPortGate.recheckEvery + 1)
        XCTAssertEqual(svc.listenedPorts(), [])
    }
}
