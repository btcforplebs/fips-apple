import XCTest
import SwiftUI
import AppKit
import FipsNodeKeys
import NetworkExtension

/// "Use an existing node key" on the Mac. No real key anywhere: the key is
/// the NIP-19 spec's example, the keychain is in memory, and the npub is a
/// stand-in (the engine's FipsNodeNpub is not linked into these tests).
@MainActor
final class NodeKeyImportTests: XCTestCase {
    /// NIP-19's example secret key and its public key.
    private let exampleNsec = "nsec1vl029mgpspedva04g90vltkh6fvh240zqtv9k0t9af8935ke9laqsnlfe5"
    private let exampleNpub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
    private let thisMacNpub = "npub1thismacstandin"

    private func npubFor(_ key: NodeKey) -> String? {
        key == (try? NodeKey(nsec: exampleNsec)) ? exampleNpub : thisMacNpub
    }

    private final class Count { var n = 0 }

    private func makeModel(_ changes: Count = Count()) -> (NodeKeyModel, NodeKeyStore) {
        let store = NodeKeyStore(accessGroup: "test.group", backend: InMemoryKeychain())
        let model = NodeKeyModel(store: store, npubFor: npubFor, onChange: { changes.n += 1 })
        return (model, store)
    }

    /// The Mac always has a key (made silently on first run), so an import
    /// always asks first, and nothing is written until Replace.
    func testImportAsksBeforeReplacingAndWritesOnlyOnReplace() throws {
        let changes = Count()
        let (model, store) = makeModel(changes)
        let before = try XCTUnwrap(store.load(), "the first key is made silently")
        XCTAssertEqual(model.npub, thisMacNpub)

        model.importKey(exampleNsec)
        XCTAssertEqual(model.pending, .imported(try NodeKey(nsec: exampleNsec)))
        XCTAssertEqual(try store.load(), before, "nothing written before Replace")
        XCTAssertEqual(changes.n, 0)

        model.cancelReplace()
        XCTAssertNil(model.pending)
        XCTAssertEqual(try store.load(), before, "Cancel keeps the key")

        model.importKey("  \(exampleNsec)\n")
        model.confirmReplace()
        XCTAssertEqual(try store.load(), try NodeKey(nsec: exampleNsec))
        XCTAssertEqual(model.npub, exampleNpub, "the page shows the address this Mac took")
        XCTAssertEqual(changes.n, 1, "the app restarts the tunnel once")
    }

    func testNotANodeKeyIsRefusedWithoutAsking() throws {
        let (model, store) = makeModel()
        let before = try store.load()
        for text in [exampleNpub, "hello", "nsec1vl029mgpspedva04g90vltkh6fvh240zqtv9k0t9af8935ke9laqsnlfe4"] {
            model.importKey(text)
            XCTAssertNil(model.pending, "no confirm for a refused text")
            XCTAssertNotNil(model.message)
        }
        XCTAssertEqual(try store.load(), before)
    }

    /// Tron: a tunnel still connecting or reasserting read the old key too,
    /// so it restarts; an off node is never turned on.
    func testRestartCoversEveryUpState() {
        for s in [NEVPNStatus.connected, .connecting, .reasserting] { XCTAssertTrue(KeyRestart.needed(s), "\(s.rawValue)") }
        for s in [NEVPNStatus.disconnected, .disconnecting, .invalid] { XCTAssertFalse(KeyRestart.needed(s), "\(s.rawValue)") }
    }

    /// Tron: a failed restart is said, not hidden.
    func testFailedRestartSaysFIPSMayBeOff() {
        struct Boom: LocalizedError { var errorDescription: String? { "boom" } }
        let m = KeyRestart.problem(Boom())
        XCTAssertTrue(m.contains("boom"))
        XCTAssertTrue(m.contains("Turn FIPS on again"))
    }

    func testConfirmNamesTheNewAndOldAddress() {
        let m = NodeKeyImportWords.confirmMessage(new: exampleNpub, current: thisMacNpub)
        XCTAssertTrue(m.contains("This Mac becomes \(exampleNpub)."))
        XCTAssertTrue(m.contains(thisMacNpub))
        XCTAssertTrue(m.contains("gone unless you saved it"))
    }

    /// Node keys only: no line may invite an account key. "account" only
    /// ever appears in a "not ... never" warning.
    func testWordsNeverSuggestAnAccountKey() {
        for line in NodeKeyImportWords.all {
            let l = line.lowercased()
            XCTAssertFalse(l.contains("nostr key"), line)
            XCTAssertFalse(l.contains("your nostr"), line)
            XCTAssertFalse(l.contains("account key") && !(l.contains("not a nostr account key") && l.contains("never paste an account key")), line)
        }
        XCTAssertTrue(NodeKeyImportWords.menuItem.contains("Node Key"))
    }

    /// The still for review: `TEST_RUNNER_FIPS_STILL_DIR=<dir> xcodebuild test`
    /// writes <dir>/node-key-import.png. Skipped otherwise.
    func testStill() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FIPS_STILL_DIR"] else {
            throw XCTSkip("set TEST_RUNNER_FIPS_STILL_DIR for the still")
        }
        let (model, _) = makeModel()
        let host = NSHostingView(rootView: NodeKeyImportView(model: model, npubFor: npubFor)
            .frame(width: 520, height: 420)
            .preferredColorScheme(.dark))
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 420)
        let w = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        w.title = NodeKeyImportWords.title
        w.appearance = NSAppearance(named: .darkAqua)
        w.contentView = host
        w.orderFront(nil)
        try await Task.sleep(for: .seconds(1))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("node-key-import.png"))
        w.orderOut(nil)
    }
}
