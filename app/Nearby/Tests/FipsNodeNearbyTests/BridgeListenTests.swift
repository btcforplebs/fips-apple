import XCTest
import Darwin
@testable import FipsNodeNearby

/// `listen` / `unlisten` (docs/BRIDGE_CONTRACT.md): the table's rules.
final class BridgeListensTests: XCTestCase {
    func testListenRangeOwnershipAndCaps() {
        var t = BridgeListens()
        XCTAssertEqual(t.listen(port: 8080, app: "NV"), .listening(changed: true))
        XCTAssertEqual(t.listen(port: 8080, app: "NV"), .listening(changed: false), "again is fine")
        if case let .refused(error, _) = t.listen(port: 8080, app: "Other") { XCTAssertEqual(error, "addr_in_use") } else { XCTFail() }
        for p: UInt16 in [0, 79, 81, 443, 1023, 16384, 49152, 65535] {
            if case let .refused(error, _) = t.listen(port: p, app: "NV") { XCTAssertEqual(error, "permission_denied", "\(p)") } else { XCTFail("\(p)") }
        }
        XCTAssertEqual(t.listen(port: 1024, app: "NV"), .listening(changed: true))
        XCTAssertEqual(t.listen(port: 16383, app: "NV"), .listening(changed: true))
        XCTAssertEqual(t.listened, [1024, 8080, 16383])
        // Port 80, Nostr Vault's mesh port, is the one port below 1024 allowed.
        XCTAssertEqual(t.listen(port: 80, app: "NV"), .listening(changed: true))
        XCTAssertTrue(t.unlisten(port: 80, app: "NV"))

        // Only the holder unlistens.
        XCTAssertFalse(t.unlisten(port: 8080, app: "Other"))
        XCTAssertEqual(t.listened, [1024, 8080, 16383])
        XCTAssertTrue(t.unlisten(port: 8080, app: "NV"))
        XCTAssertFalse(t.unlisten(port: 8080, app: "NV"), "already closed")
        XCTAssertEqual(t.listened, [1024, 16383])

        // Per app, then in total.
        var c = BridgeListens()
        for i in 0..<BridgeListens.maxPerApp { XCTAssertEqual(c.listen(port: 2000 + UInt16(i), app: "a"), .listening(changed: true)) }
        if case let .refused(error, _) = c.listen(port: 3000, app: "a") { XCTAssertEqual(error, "out_of_memory") } else { XCTFail() }
        for app in 0..<10 { for i in 0..<BridgeListens.maxPerApp { _ = c.listen(port: 4000 + UInt16(app * 10 + i), app: "app\(app)") } }
        XCTAssertEqual(c.listened.count, BridgeListens.maxTotal, "names are free, so the table has its own cap")
        c.reset()
        XCTAssertEqual(c.listened, [])
    }

    func testParse() {
        func j(_ s: String) -> Data { Data(s.utf8) }
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"listen","port":8080}"#)), .listen(port: 8080))
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"unlisten","port":8080,"app":"NV"}"#)), .unlisten(port: 8080))
        for bad in [#""8080""#, "8080.5", "-1", "65536", "true", "null"] {
            XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"listen","port":\#(bad)}"#)), .badPort(op: "listen"), bad)
        }
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"unlisten"}"#)), .badPort(op: "unlisten"))
    }
}

/// The real socket service with a fake firewall push.
final class BridgeListenServiceTests: XCTestCase {
    final class Pushes: @unchecked Sendable {
        var sets: [[UInt16]] = []
        var rc: Int32 = 0
        let lock = NSLock()
        var last: [UInt16]? { lock.withLock { sets.last } }
    }

    func makeService(port: UInt16, pushes: Pushes, contractOnly: Bool = false) -> BridgeControlService {
        let node = NearbyNode(
            statusJSON: { Data(#"{"running":true}"#.utf8) },
            control: { _, _, _ in (-1, "") },
            setListenPorts: { ports in pushes.lock.withLock { pushes.sets.append(ports); return pushes.rc } })
        return BridgeControlService(node: node, port: port, contractOnly: contractOnly)
    }

    func testListenOpensThePortInTheFirewallAndUnlistenClosesIt() throws {
        let pushes = Pushes()
        let svc = makeService(port: 44260, pushes: pushes)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let nv = BridgeClient(port: 44260, timeout: 2, app: "Nostr Vault")
        let other = BridgeClient(port: 44260, timeout: 2, app: "Other")

        try nv.listen(8080)
        XCTAssertEqual(pushes.last, [8080])
        try nv.listen(8081)
        XCTAssertEqual(pushes.last, [8080, 8081])
        XCTAssertEqual(svc.listenedPorts(), [8080, 8081])

        XCTAssertThrowsError(try other.listen(8080)) { XCTAssertEqual(($0 as? BridgeClient.Refused)?.error, "addr_in_use") }
        XCTAssertThrowsError(try nv.listen(443)) { XCTAssertEqual(($0 as? BridgeClient.Refused)?.error, "permission_denied") }
        let bad = try XCTUnwrap((try? JSONSerialization.jsonObject(with: nv.ask(#"{"v":1,"op":"listen","port":"x"}"#))) as? [String: Any])
        XCTAssertEqual(bad["error"] as? String, "invalid_input")
        XCTAssertEqual(pushes.last, [8080, 8081], "refusals push nothing")

        // Another app's unlisten answers but leaves the port open.
        try other.unlisten(8080)
        XCTAssertEqual(svc.listenedPorts(), [8080, 8081])
        try nv.unlisten(8080)
        XCTAssertEqual(pushes.last, [8081])
        XCTAssertEqual(svc.listenedPorts(), [8081])
    }

    /// No node to take the port: the listen is refused and undone, so the
    /// table never says open while the filter is shut.
    func testNoNodeRefusesAndUndoes() throws {
        let pushes = Pushes(); pushes.rc = -3
        let svc = makeService(port: 44261, pushes: pushes)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertThrowsError(try BridgeClient(port: 44261, timeout: 2, app: "NV").listen(8080)) {
            XCTAssertEqual(($0 as? BridgeClient.Refused)?.error, "not_connected")
        }
        XCTAssertEqual(svc.listenedPorts(), [])
    }

    /// Listens clear when the tunnel restarts (stop, start).
    func testRestartClearsListens() throws {
        let pushes = Pushes()
        let svc = makeService(port: 44262, pushes: pushes)
        svc.start()
        Thread.sleep(forTimeInterval: 0.2)
        try BridgeClient(port: 44262, timeout: 2, app: "NV").listen(8080)
        XCTAssertEqual(svc.listenedPorts(), [8080])
        svc.stop()
        Thread.sleep(forTimeInterval: 0.2) // the socket closes on its cancel handler
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(svc.listenedPorts(), [])
        // And the same app can take it again.
        try BridgeClient(port: 44262, timeout: 2, app: "Other").listen(8080)
        XCTAssertEqual(pushes.last, [8080])
    }

    /// The Mac's bridge (contract only): listen gets no reply and opens nothing.
    func testContractOnlyNeverListens() {
        let pushes = Pushes()
        let svc = makeService(port: 44263, pushes: pushes, contractOnly: true)
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let c = BridgeClient(port: 44263, timeout: 0.5, app: "NV")
        XCTAssertThrowsError(try c.listen(8080)) { XCTAssertEqual($0 as? BridgeClient.Failure, .noReply) }
        XCTAssertThrowsError(try c.unlisten(8080)) { XCTAssertEqual($0 as? BridgeClient.Failure, .noReply) }
        XCTAssertEqual(pushes.lock.withLock { pushes.sets.count }, 0)
        XCTAssertEqual(svc.listenedPorts(), [])
    }
}
