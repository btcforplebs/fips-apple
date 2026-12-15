import XCTest
import Darwin
@testable import FipsRadioLanes

final class NpubTests: XCTestCase {
    // NIP-19's example.
    let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
    let hex = "7e7e9c42a91bfef19fa929e5fda1b72e0ebc1a4c1141673e2794234d86addf4e"

    func testVector() {
        let key = Npub.decode(npub)
        XCTAssertEqual(key.map { $0.map { String(format: "%02x", $0) }.joined() }, hex)
        XCTAssertEqual(key.flatMap(Npub.encode), npub)
    }

    func testRefusesBadChecksumAndShape() {
        var bad = Array(npub); bad[20] = bad[20] == "q" ? "p" : "q"
        XCTAssertNil(Npub.decode(String(bad)))
        XCTAssertNil(Npub.decode("nsec1vl029mgpspedva04g90vltkh6fvh240zqtv9k0t9af8935ke9laqsnlfe5"))
        XCTAssertNil(Npub.decode(String(npub.dropLast())))
        XCTAssertNil(Npub.encode([1, 2, 3]))
    }

    func testRoundTrip() {
        for seed in 0..<20 {
            let k = (0..<32).map { UInt8(($0 * 37 + seed * 11) & 0xff) }
            XCTAssertEqual(Npub.encode(k).flatMap(Npub.decode), k)
        }
    }
}

final class BLEWireTests: XCTestCase {
    func testPSMLittleEndianAndTrailingBytes() {
        XCTAssertEqual(BLEWire.decodePSM(Data([0x85, 0x00])), 0x0085)
        XCTAssertEqual(BLEWire.decodePSM(Data([0x34, 0x12, 0xff, 0xee])), 0x1234)
        XCTAssertNil(BLEWire.decodePSM(Data([0x01])))
        XCTAssertNil(BLEWire.decodePSM(Data([0, 0])))
        XCTAssertNil(BLEWire.decodePSM(nil))
        XCTAssertEqual(BLEWire.encodePSM(0x00c1), Data([0xc1, 0x00]))
        XCTAssertEqual(BLEWire.decodePSM(BLEWire.encodePSM(0x1001)), 0x1001)
    }

    func testUUIDsAreMycosAndUpstreams() {
        XCTAssertEqual(BLEWire.serviceUUID.lowercased(), "9c90b790-2cc5-42c0-9f87-c9cc40648f4c")
        XCTAssertEqual(BLEWire.psmServiceDataUUID16, "9C90")
        XCTAssertEqual(BLEWire.psmCharacteristicUUID, "ABDD3056-28FA-441D-A470-55A75A52553A")
    }

    func testExchange() {
        let key = [UInt8](repeating: 7, count: 32)
        let msg = BLEWire.exchangeMessage(pubkey: key)!
        XCTAssertEqual(msg.count, 33)
        XCTAssertEqual(msg.first, 0x00)
        XCTAssertEqual(BLEWire.parseExchange(msg), key)
        XCTAssertNil(BLEWire.parseExchange(Data([0x01] + key)))
        XCTAssertNil(BLEWire.parseExchange(Data([0x00] + [UInt8](repeating: 0, count: 32))))
        XCTAssertNil(BLEWire.parseExchange(msg.dropLast()))
        XCTAssertNil(BLEWire.exchangeMessage(pubkey: [1]))
    }

    /// The tie-break must pick exactly one side for any pair.
    func testKeepOutboundIsAntisymmetric() {
        for i in 0..<30 {
            let a = (0..<32).map { UInt8(($0 + i) & 0xff) }
            let b = (0..<32).map { UInt8(($0 * 3 + i + 1) & 0xff) }
            XCTAssertNotEqual(BLEWire.keepOutbound(ours: a, theirs: b), BLEWire.keepOutbound(ours: b, theirs: a))
        }
        // node address = SHA-256(pubkey)[0..16]
        XCTAssertEqual(BLEWire.nodeAddr([UInt8](repeating: 0, count: 32)).count, 16)
    }

    /// Nothing we put on air may carry an address: the PSM value is 2 bytes,
    /// the exchange a fixed 33-byte key message.
    func testOnAirPayloadsCarryNoAddress() {
        XCTAssertEqual(BLEWire.encodePSM(0xffff).count, 2)
        XCTAssertEqual(BLEWire.exchangeMessage(pubkey: [UInt8](repeating: 9, count: 32))?.count, 33)
    }
}

final class FMPDeframerTests: XCTestCase {
    static func msg1() -> Data { Data([0x01, 0x00, 110, 0]) + Data(repeating: 0xaa, count: 110) }
    static func msg2() -> Data { Data([0x02, 0x00, 65, 0]) + Data(repeating: 0xbb, count: 65) }
    static func est(_ len: Int) -> Data {
        Data([0x00, 0x00, UInt8(len & 0xff), UInt8(len >> 8)]) + Data(repeating: 0xcc, count: 12 + len + 16)
    }

    func testSizes() {
        XCTAssertEqual(Self.msg1().count, 114)
        XCTAssertEqual(Self.msg2().count, 69)
        XCTAssertEqual(Self.est(100).count, 132)
    }

    func testSplitsCoalescedAndFragmented() throws {
        var d = FMPDeframer()
        let stream = Self.msg1() + Self.msg2() + Self.est(300) + Self.est(0)
        var out: [Data] = []
        var i = 0
        while i < stream.count {             // odd chunk sizes, across boundaries
            let n = min(37, stream.count - i)
            out += try d.push(stream.subdata(in: i..<(i + n)))
            i += n
        }
        XCTAssertEqual(out, [Self.msg1(), Self.msg2(), Self.est(300), Self.est(0)])
        XCTAssertEqual(d.buffered, 0)
    }

    func testOnePushManyPackets() throws {
        var d = FMPDeframer()
        XCTAssertEqual(try d.push(Self.est(5) + Self.est(6) + Self.est(7).prefix(10)).count, 2)
        XCTAssertEqual(d.buffered, 10)
    }

    func testRefusesUnframedStreams() {
        var d = FMPDeframer()
        XCTAssertThrowsError(try d.push(Data([0x10, 0, 0, 0]))) { XCTAssertEqual($0 as? FMPDeframer.Failure, .unknownVersion(1)) }
        d = FMPDeframer()
        XCTAssertThrowsError(try d.push(Data([0x05, 0, 0, 0]))) { XCTAssertEqual($0 as? FMPDeframer.Failure, .unknownPhase(5)) }
        d = FMPDeframer()
        XCTAssertThrowsError(try d.push(Data([0x01, 0, 10, 0]))) { XCTAssertEqual($0 as? FMPDeframer.Failure, .handshakeSize(phase: 1, got: 10)) }
        d = FMPDeframer(maxPacket: 1500)
        XCTAssertThrowsError(try d.push(Data([0x00, 0, 0xdd, 0x05]))) // 1501 + 32
        d = FMPDeframer(maxPacket: 1500)
        XCTAssertNoThrow(try d.push(Self.est(1468)))                // exactly 1500
    }
}

// MARK: - sessions

final class FakeChannel: ByteChannel {
    var onBytes: ((Data) -> Void)?
    var onClosed: (() -> Void)?
    var opened = false, closed = false
    var written: [Data] = []
    func open() { opened = true }
    func write(_ d: Data) { written.append(d) }
    func close() { closed = true }
    func peerSends(_ d: Data) { onBytes?(d) }
    func peerHangsUp() { onClosed?() }
}

final class FakeLink: EngineLink {
    var onFromEngine: ((Data) -> Void)?
    var toEngineLog: [Data] = []
    var closed = false
    func toEngine(_ p: Data) { toEngineLog.append(p) }
    func close() { closed = true }
}

final class PeerSessionTests: XCTestCase {
    let ours = [UInt8](repeating: 1, count: 32)
    let theirs = [UInt8](repeating: 2, count: 32)

    func testExchangeThenPacketsBothWays() {
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: .outbound, ourKey: ours, tag: "t")
        var got: [UInt8]?
        s.onIdentified = { _, k in got = k }
        s.start()
        XCTAssertTrue(ch.opened)
        XCTAssertEqual(ch.written, [BLEWire.exchangeMessage(pubkey: ours)!])
        // Exchange and the first packet in one read, split oddly.
        let wire = BLEWire.exchangeMessage(pubkey: theirs)! + FMPDeframerTests.msg1()
        ch.peerSends(wire.prefix(20)); ch.peerSends(wire.dropFirst(20))
        XCTAssertEqual(got, theirs)
        XCTAssertEqual(s.state, .identified)
        let link = FakeLink()
        s.attach(link)
        XCTAssertEqual(s.state, .linked)
        XCTAssertEqual(link.toEngineLog, [FMPDeframerTests.msg1()], "held packet delivered on attach")
        ch.peerSends(FMPDeframerTests.est(10))
        XCTAssertEqual(link.toEngineLog.count, 2)
        link.onFromEngine?(FMPDeframerTests.msg2())
        XCTAssertEqual(ch.written.last, FMPDeframerTests.msg2())
        XCTAssertEqual(s.peerNpub, Npub.encode(theirs))
    }

    func testBadExchangeCloses() {
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: .inbound, ourKey: ours, tag: "t")
        var why: String?
        s.onClosed = { _, w in why = w }
        s.start()
        ch.peerSends(Data([0x01] + theirs))
        XCTAssertEqual(s.state, .closed)
        XCTAssertTrue(ch.closed)
        XCTAssertEqual(why, "bad pubkey exchange")
    }

    func testOwnKeyCloses() {
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: .inbound, ourKey: ours, tag: "t")
        s.start()
        ch.peerSends(BLEWire.exchangeMessage(pubkey: ours)!)
        XCTAssertEqual(s.state, .closed)
    }

    func testExchangeTimeout() {
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: .outbound, ourKey: ours, tag: "t", timeout: 0.1)
        let e = expectation(description: "closed")
        s.onClosed = { _, why in XCTAssertEqual(why, "pubkey exchange timed out"); e.fulfill() }
        s.start()
        wait(for: [e], timeout: 2)
    }

    func testUnframedStreamClosesAndClosesLink() {
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: .outbound, ourKey: ours, tag: "t")
        s.start()
        ch.peerSends(BLEWire.exchangeMessage(pubkey: theirs)!)
        let link = FakeLink()
        s.attach(link)
        ch.peerSends(Data([0x70, 0, 0, 0]))
        XCTAssertEqual(s.state, .closed)
        XCTAssertTrue(link.closed)
    }

    func testPeerHangUpClosesLink() {
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: .outbound, ourKey: ours, tag: "t")
        s.start()
        ch.peerSends(BLEWire.exchangeMessage(pubkey: theirs)!)
        let link = FakeLink()
        s.attach(link)
        ch.peerHangsUp()
        XCTAssertTrue(link.closed)
        XCTAssertEqual(s.state, .closed)
    }
}

final class LinkBookTests: XCTestCase {
    let ours = [UInt8](repeating: 1, count: 32)

    func key(_ b: UInt8) -> [UInt8] { [UInt8](repeating: b, count: 32) }

    func book(max: Int = 4, links: @escaping () -> EngineLink? = { FakeLink() }) -> LinkBook {
        LinkBook(ourKey: ours, maxLinks: max) { _, _, done in done(links()) }
    }

    @discardableResult
    func session(_ b: LinkBook, _ dir: PeerSession.Direction, _ k: [UInt8]) -> (PeerSession, FakeChannel) {
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: dir, ourKey: ours, tag: "t")
        b.add(s)
        ch.peerSends(BLEWire.exchangeMessage(pubkey: k)!)
        return (s, ch)
    }

    func testLinksAndCap() {
        let b = book(max: 2)
        let (a, _) = session(b, .outbound, key(2))
        let (c, _) = session(b, .outbound, key(3))
        XCTAssertEqual(a.state, .linked); XCTAssertEqual(c.state, .linked)
        let ch = FakeChannel()
        let full = PeerSession(channel: ch, direction: .outbound, ourKey: ours, tag: "t")
        XCTAssertFalse(b.add(full))
        XCTAssertEqual(full.state, .closed)
        XCTAssertEqual(b.linkedNpubs.count, 0, "listed only once the node confirms")
        a.markConfirmed(); c.markConfirmed()
        XCTAssertEqual(b.linkedNpubs.count, 2)
        a.close("x")
        XCTAssertEqual(b.count, 1)
        XCTAssertTrue(b.hasRoom)
    }

    func testSameDirectionTwiceKeepsTheOlder() {
        let b = book()
        let (first, _) = session(b, .outbound, key(2))
        let (second, _) = session(b, .outbound, key(2))
        XCTAssertEqual(first.state, .linked)
        XCTAssertEqual(second.state, .closed)
    }

    func testCrossDialFollowsUpstreamRule() {
        for k in [key(2), key(3), key(9), key(200)] {
            let b = book()
            let (inbound, _) = session(b, .inbound, k)
            let (outbound, _) = session(b, .outbound, k)
            let outboundWins = BLEWire.keepOutbound(ours: ours, theirs: k)
            XCTAssertEqual(outbound.state == .linked, outboundWins)
            XCTAssertEqual(inbound.state == .linked, !outboundWins)
            XCTAssertEqual(b.count, 1)
        }
    }

    func testNodeRefusalClosesSession() {
        let b = book(links: { nil })
        let (s, _) = session(b, .outbound, key(2))
        XCTAssertEqual(s.state, .closed)
        XCTAssertEqual(b.count, 0)
    }
}

// MARK: - bridge and relay

final class NodeBridgeWireTests: XCTestCase {
    /// The optional app name rides every request; without it the request is unchanged.
    func testAppNameIsOptionalOnEveryRequest() throws {
        let npub = "npub1mqelkzqp4659fws35h2wvr7z9caka5ml8qddj3ssnwaulwpxdd9sdc3esw"
        XCTAssertEqual(NodeBridgeWire.hello(app: nil), NodeBridgeWire.hello())
        XCTAssertEqual(NodeBridgeWire.hello(app: "  "), NodeBridgeWire.hello())
        for d in [NodeBridgeWire.hello(app: " SITS "), NodeBridgeWire.dial(npub: npub, port: 42123, app: "SITS"),
                  NodeBridgeWire.linked(npub: npub, port: 42123, app: "SITS")] {
            let o = try XCTUnwrap(JSONSerialization.jsonObject(with: d) as? [String: Any])
            XCTAssertEqual(o["app"] as? String, "SITS")
        }
        let long = NodeBridgeWire.dial(npub: npub, port: 42899, app: String(repeating: "n", count: 2000))
        XCTAssertLessThan(long.count, 512, "the bridge drops anything longer")
        XCTAssertNil((try JSONSerialization.jsonObject(with: NodeBridgeWire.dial(npub: npub, port: 1)) as? [String: Any])?["app"])
    }


    let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"

    func testHelloAndDialJSON() throws {
        let h = try JSONSerialization.jsonObject(with: NodeBridgeWire.hello()) as? [String: Any]
        XCTAssertEqual(h?["op"] as? String, "hello")
        let d = try JSONSerialization.jsonObject(with: NodeBridgeWire.dial(npub: npub, port: 42123)) as? [String: Any]
        XCTAssertEqual(d?["lane"] as? String, "radio")
        XCTAssertEqual(d?["port"] as? Int, 42123)
        XCTAssertEqual(d?["v"] as? Int, 1)
    }

    func testParseNode() {
        let ok = Data(#"{"v":1,"op":"node","running":true,"npub":"\#(npub)","udp":31000,"radio":31001}"#.utf8)
        let info = NodeBridgeWire.parseNode(ok)
        XCTAssertEqual(info?.radioPort, 31001)
        XCTAssertEqual(info?.pubkey.count, 32)
        // An older tunnel: no radio port.
        XCTAssertNil(NodeBridgeWire.parseNode(Data(#"{"v":1,"op":"node","running":true,"npub":"\#(npub)","udp":3}"#.utf8))?.radioPort)
        XCTAssertNil(NodeBridgeWire.parseNode(Data(#"{"v":1,"op":"node","running":false}"#.utf8)))
        XCTAssertNil(NodeBridgeWire.parseNode(Data(#"{"v":1,"op":"node","running":true,"npub":"npub1nope"}"#.utf8)))
    }

    func testParseDial() {
        XCTAssertEqual(NodeBridgeWire.parseDial(Data(#"{"v":1,"op":"dial","npub":"\#(npub)","rc":0}"#.utf8), npub: npub), 0)
        XCTAssertNil(NodeBridgeWire.parseDial(Data(#"{"v":1,"op":"dial","npub":"other","rc":0}"#.utf8), npub: npub))
    }
}

final class RadioRelayTests: XCTestCase {
    /// A fake engine: a UDP socket on [::1].
    func engineSocket() -> (Int32, UInt16) {
        let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        var a = Loopback.v6(port: 0)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        var got = sockaddr_in6(); var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &got) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return (fd, UInt16(bigEndian: got.sin6_port))
    }

    func testRelaysBothWaysOnV6LoopbackInRange() throws {
        let (efd, eport) = engineSocket()
        defer { close(efd) }
        let relay = try XCTUnwrap(RadioRelay(enginePort: eport))
        defer { relay.close() }
        XCTAssertTrue(NodeBridgeWire.relayPorts.contains(relay.port))

        relay.toEngine(Data("to-engine".utf8))
        var buf = [UInt8](repeating: 0, count: 64)
        var from = sockaddr_in6(); var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(efd, &buf, 64, 0, $0, &len) } }
        XCTAssertEqual(String(decoding: buf[0..<max(0, n)], as: UTF8.self), "to-engine")
        XCTAssertEqual(UInt16(bigEndian: from.sin6_port), relay.port)

        let e = expectation(description: "from engine")
        relay.onFromEngine = { d in XCTAssertEqual(d, Data("to-radio".utf8)); e.fulfill() }
        var to = Loopback.v6(port: relay.port)
        let msg = Data("to-radio".utf8)
        _ = msg.withUnsafeBytes { b in withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(efd, b.baseAddress, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } } }
        wait(for: [e], timeout: 2)
    }

    func testHoldsUntilEnginePortKnown() throws {
        let (efd, eport) = engineSocket()
        defer { close(efd) }
        let relay = try XCTUnwrap(RadioRelay(enginePort: nil))
        defer { relay.close() }
        relay.toEngine(Data("early".utf8))
        relay.setEnginePort(eport)
        var buf = [UInt8](repeating: 0, count: 64)
        let n = recv(efd, &buf, 64, 0)
        XCTAssertEqual(String(decoding: buf[0..<max(0, n)], as: UTF8.self), "early")
    }
}

// MARK: - Tron review fixes

final class ReviewFixTests: XCTestCase {
    let ours = [UInt8](repeating: 1, count: 32)
    let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"

    func testLinkedWire() throws {
        let q = try JSONSerialization.jsonObject(with: NodeBridgeWire.linked(npub: npub, port: 42200)) as? [String: Any]
        XCTAssertEqual(q?["op"] as? String, "linked")
        XCTAssertNil(q?["lane"])
        let up = Data(#"{"v":1,"op":"linked","npub":"\#(npub)","port":42200,"up":true}"#.utf8)
        XCTAssertEqual(NodeBridgeWire.parseLinked(up, npub: npub, port: 42200), true)
        XCTAssertNil(NodeBridgeWire.parseLinked(up, npub: npub, port: 42201), "another relay's answer")
        XCTAssertEqual(NodeBridgeWire.parseLinked(Data(#"{"v":1,"op":"linked","npub":"\#(npub)","port":42200,"up":false}"#.utf8), npub: npub, port: 42200), false)
    }

    /// M2: a newcomer claiming the key of a CONFIRMED session never evicts it.
    func testConfirmedSessionIsNeverEvicted() {
        for k in [[UInt8](repeating: 2, count: 32), [UInt8](repeating: 9, count: 32), [UInt8](repeating: 200, count: 32)] {
            let b = LinkBook(ourKey: ours) { _, _, done in done(FakeLink()) }
            let ch1 = FakeChannel()
            let real = PeerSession(channel: ch1, direction: .inbound, ourKey: ours, tag: "real")
            b.add(real); ch1.peerSends(BLEWire.exchangeMessage(pubkey: k)!)
            real.markConfirmed()
            XCTAssertTrue(real.confirmed)
            let ch2 = FakeChannel()
            let fake = PeerSession(channel: ch2, direction: .outbound, ourKey: ours, tag: "fake")
            b.add(fake); ch2.peerSends(BLEWire.exchangeMessage(pubkey: k)!)
            XCTAssertEqual(real.state, .linked, "confirmed link kept")
            XCTAssertEqual(fake.state, .closed)
            XCTAssertEqual(b.linkedNpubs, [Npub.encode(k)!])
        }
    }

    func testUnconfirmedIsNotListedAndConfirmNeedsALink() {
        let b = LinkBook(ourKey: ours) { _, _, done in done(nil) }
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: .outbound, ourKey: ours, tag: "t")
        var ended: String?
        b.add(s) { ended = $0 }
        ch.peerSends(BLEWire.exchangeMessage(pubkey: [UInt8](repeating: 3, count: 32))!)
        s.markConfirmed()
        XCTAssertFalse(s.confirmed, "a closed (never linked) session can't be confirmed")
        XCTAssertEqual(ended, "node did not dial", "the end hook fires for every close")
        XCTAssertTrue(b.linkedNpubs.isEmpty)
    }

    func testEndHookFiresWhenFull() {
        let b = LinkBook(ourKey: ours, maxLinks: 0) { _, _, done in done(FakeLink()) }
        var ended: String?
        XCTAssertFalse(b.add(PeerSession(channel: FakeChannel(), direction: .outbound, ourKey: ours, tag: "t")) { ended = $0 })
        XCTAssertEqual(ended, "lane full")
    }

    /// S3: only the hello port reaches the radio side; another app on [::1] is dropped.
    func testRelayIgnoresOtherLocalSenders() throws {
        let t = RadioRelayTests()
        let (engine, eport) = t.engineSocket()
        let (other, _) = t.engineSocket()
        defer { close(engine); close(other) }
        let relay = try XCTUnwrap(RadioRelay(enginePort: eport))
        defer { relay.close() }
        var got: [String] = []
        let e = expectation(description: "engine datagram")
        relay.onFromEngine = { d in got.append(String(decoding: d, as: UTF8.self)); if got.contains("engine") { e.fulfill() } }
        func send(_ fd: Int32, _ s: String) {
            var to = Loopback.v6(port: relay.port)
            let m = Array(s.utf8)
            _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, m, m.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        }
        send(other, "intruder")
        send(engine, "engine")
        wait(for: [e], timeout: 2)
        XCTAssertEqual(got, ["engine"])
    }
}

/// LogePhone 12-09: a tunnel restart moved the radio port and the lane kept
/// building relays for the old one.
final class NodeRestartTests: XCTestCase {
    private func info(_ k: UInt8, _ port: UInt16?) -> NodeBridgeWire.NodeInfo {
        .init(npub: "n", pubkey: [UInt8](repeating: k, count: 32), radioPort: port)
    }
    func testFirstAnswerIsNotARestart() {
        XCTAssertFalse(BLELane.nodeChanged(from: nil, to: info(1, 5000)))
    }
    func testSameNodeSamePortIsNotARestart() {
        XCTAssertFalse(BLELane.nodeChanged(from: info(1, 5000), to: info(1, 5000)))
    }
    func testNewPortIsARestart() {
        XCTAssertTrue(BLELane.nodeChanged(from: info(1, 5000), to: info(1, 5001)))
    }
    func testNewKeyIsARestart() {
        XCTAssertTrue(BLELane.nodeChanged(from: info(1, 5000), to: info(2, 5000)))
    }
    /// Tron M1: hello now runs for the lane's lifetime, so one lost
    /// datagram must not count as the node going away.
    func testOneOrTwoMissedHellosAreNotGone() {
        XCTAssertFalse(BLELane.nodeGone(nil, missed: 1))
        XCTAssertFalse(BLELane.nodeGone(nil, missed: 2))
    }
    func testThreeMissedHellosAreGone() {
        XCTAssertTrue(BLELane.nodeGone(nil, missed: 3))
    }
    func testNoRadioPortIsGoneAtOnce() {
        XCTAssertTrue(BLELane.nodeGone(info(1, nil), missed: 0))
    }
    func testAnswerWithPortIsNotGone() {
        XCTAssertFalse(BLELane.nodeGone(info(1, 5000), missed: 0))
    }
}

/// The app holds a background task on each poke: every packet, in either
/// direction, must poke, or a heartbeat that woke us is dropped mid-relay.
final class RadioWakeTests: XCTestCase {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    override func tearDown() { RadioWake.set(nil) }

    func testPacketsBothWaysPoke() {
        let pokes = Counter()
        RadioWake.set { pokes.bump() }
        let ch = FakeChannel()
        let s = PeerSession(channel: ch, direction: .outbound, ourKey: [UInt8](repeating: 1, count: 32), tag: "t")
        s.start()
        ch.peerSends(BLEWire.exchangeMessage(pubkey: [UInt8](repeating: 2, count: 32))!)
        let link = FakeLink()
        s.attach(link)
        let beforeIn = pokes.value
        ch.peerSends(FMPDeframerTests.est(10))
        XCTAssertGreaterThan(pokes.value, beforeIn, "radio -> engine pokes")
        let beforeOut = pokes.value
        link.onFromEngine?(FMPDeframerTests.msg2())
        XCTAssertGreaterThan(pokes.value, beforeOut, "engine -> radio pokes")
        s.close("done")
    }

    func testNoHookIsHarmless() {
        RadioWake.set(nil)
        RadioWake.poke()
    }
}
