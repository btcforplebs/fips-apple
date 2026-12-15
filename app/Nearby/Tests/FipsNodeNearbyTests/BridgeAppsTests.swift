import XCTest
@testable import FipsNodeNearby

/// Home's "Apps using this node": the optional `app` field on the bridge,
/// the tunnel's per-run log, and the app's merged book.
final class BridgeAppsTests: XCTestCase {
    private func j(_ s: String) -> Data { Data(s.utf8) }

    func testAppFieldIsOptionalAndChangesNoRequest() {
        XCTAssertEqual(BridgeControl.parseWithApp(j(#"{"v":1,"op":"hello"}"#))?.app, "")
        let named = BridgeControl.parseWithApp(j(#"{"v":1,"op":"status","app":"  Nostr Vault \n"}"#))
        XCTAssertEqual(named?.request, .status)
        XCTAssertEqual(named?.app, "Nostr Vault")
        XCTAssertEqual(BridgeControl.parseWithApp(j(#"{"v":1,"op":"hello","app":"media.loge.dtcevents"}"#))?.app,
                       "media.loge.dtcevents")
        XCTAssertEqual(BridgeControl.parseWithApp(j(#"{"v":1,"op":"hello","app":42}"#))?.app, "", "not a string: unnamed")
        XCTAssertNil(BridgeControl.parseWithApp(j(#"{"v":2,"op":"hello","app":"x"}"#)), "a bad request is never logged")
    }

    func testNameIsCleanedAndCapped() {
        XCTAssertEqual(BridgeAppLog.name("a\u{0}b\u{7}c"), "abc")
        XCTAssertEqual(BridgeAppLog.name(String(repeating: "x", count: 500)).count, BridgeAppLog.maxName)
        XCTAssertEqual(BridgeAppLog.name(nil), "")
    }

    func testLogKeepsFirstAndLastSeen() {
        var log = BridgeAppLog()
        log.record("NV", now: Date(timeIntervalSince1970: 100))
        log.record("NV", now: Date(timeIntervalSince1970: 250))
        log.record("", now: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(log.sorted, [BridgeApp(name: "NV", firstSeen: 100, lastSeen: 250),
                                    BridgeApp(name: "", firstSeen: 200, lastSeen: 200)])
        XCTAssertEqual(BridgeAppBook.parse(log.json()), log.sorted, "the tunnel's reply round-trips")
    }

    /// A named app is never pushed under "Unnamed app" by chattier traffic.
    func testNamedAppsSortAboveUnnamed() {
        var log = BridgeAppLog()
        log.record("Nostr Vault", now: Date(timeIntervalSince1970: 100))
        log.record("", now: Date(timeIntervalSince1970: 900))
        log.record("SITS", now: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(log.sorted.map(\.name), ["SITS", "Nostr Vault", ""])
        let book = BridgeAppBook.merge([], log.sorted, now: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(book.map(\.name), ["SITS", "Nostr Vault", ""])
    }

    func testFloodOfNamesStaysBounded() {
        var log = BridgeAppLog()
        log.record("real", now: Date(timeIntervalSince1970: 10_000))
        for i in 0..<1000 { log.record("junk\(i)", now: Date(timeIntervalSince1970: Double(i))) }
        XCTAssertEqual(log.apps.count, BridgeAppLog.maxApps)
        XCTAssertNotNil(log.apps["real"], "the longest-quiet go first, not the one seen most recently")
    }

    func testBookMergesAcrossRuns() {
        let now = Date(timeIntervalSince1970: 1000)
        let book = [BridgeApp(name: "NV", firstSeen: 50, lastSeen: 60)]
        let run = [BridgeApp(name: "NV", firstSeen: 100, lastSeen: 300), BridgeApp(name: "DTC", firstSeen: 200, lastSeen: 200)]
        XCTAssertEqual(BridgeAppBook.merge(book, run, now: now), [BridgeApp(name: "NV", firstSeen: 50, lastSeen: 300),
                                                                  BridgeApp(name: "DTC", firstSeen: 200, lastSeen: 200)])
        XCTAssertEqual(BridgeAppBook.merge(run, [], now: now), BridgeAppBook.merge([], run, now: now))
    }

    /// Tron 3: a burst of made-up names never pushes a real app out of the book;
    /// only 30 days of quiet does.
    func testFloodCannotEvictFromBookButAgeDoes() {
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        let nv = BridgeApp(name: "Nostr Vault", firstSeen: now.timeIntervalSince1970 - 86_400, lastSeen: now.timeIntervalSince1970 - 3600)
        var book = [nv]
        for burst in 0..<4 {
            var log = BridgeAppLog()
            for i in 0..<100 { log.record("junk\(burst)-\(i)", now: now) }
            book = BridgeAppBook.merge(book, log.sorted, now: now)
        }
        XCTAssertTrue(book.contains(nv))
        let later = now.addingTimeInterval(BridgeAppBook.maxAge)
        XCTAssertFalse(BridgeAppBook.merge(book, [], now: later).contains { $0.name == "Nostr Vault" })
    }

    /// Tron 4: a long name can't push the request past 512 bytes (dropped = "node off").
    func testClientCapsItsName() throws {
        let sent = BridgeClient(app: String(repeating: "n", count: 2000)).named(#"{"v":1,"op":"status"}"#)
        XCTAssertLessThan(sent.utf8.count, 512)
        let parsed = try XCTUnwrap(BridgeControl.parseWithApp(Data(sent.utf8)))
        XCTAssertEqual(parsed.request, .status)
        XCTAssertEqual(parsed.app.count, BridgeAppLog.maxName)
    }

    func testBookPersists() {
        let d = UserDefaults(suiteName: "BridgeAppsTests")!
        d.removePersistentDomain(forName: "BridgeAppsTests")
        XCTAssertEqual(BridgeAppBook.load(d), [])
        let apps = [BridgeApp(name: "NV", firstSeen: 1, lastSeen: 2)]
        BridgeAppBook.save(apps, d)
        XCTAssertEqual(BridgeAppBook.load(d), apps)
    }
}
