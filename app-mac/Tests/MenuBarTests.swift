import XCTest
import AppKit

final class MenuBarTests: XCTestCase {
    func testPeerCountReadsShowPeers() {
        XCTAssertEqual(MenuBarText.peerCount(Data(#"{"peers":[]}"#.utf8)), 0)
        XCTAssertEqual(MenuBarText.peerCount(Data(#"{"peers":[{"npub":"a"},{"npub":"b"}]}"#.utf8)), 2)
        XCTAssertNil(MenuBarText.peerCount(Data(#"{"sessions":[]}"#.utf8)), "another reply is not 0 peers")
        XCTAssertNil(MenuBarText.peerCount(Data("not json".utf8)))
    }

    func testPeerWords() {
        XCTAssertEqual(MenuBarText.peers(nil), "Peers: checking…")
        XCTAssertEqual(MenuBarText.peers(0), "No peers yet")
        XCTAssertEqual(MenuBarText.peers(1), "1 peer")
        XCTAssertEqual(MenuBarText.peers(3), "3 peers")
    }

    /// The menu bar icon is a dot, not a template: #5ab7e0 in the middle when
    /// on, grey when off, nothing in the corners.
    func testDotIsBlueOnAndGreyOff() throws {
        let on = FipsMark.image(on: true), off = FipsMark.image(on: false)
        XCTAssertFalse(on.isTemplate)
        XCTAssertFalse(off.isTemplate)
        XCTAssertEqual(on.size, NSSize(width: 18, height: 18))
        let c = try XCTUnwrap(pixel(on, x: 9, y: 9)?.usingColorSpace(.sRGB))
        XCTAssertEqual(c.redComponent * 255, 0x5A, accuracy: 2)
        XCTAssertEqual(c.greenComponent * 255, 0xB7, accuracy: 2)
        XCTAssertEqual(c.blueComponent * 255, 0xE0, accuracy: 2)
        XCTAssertEqual(pixel(on, x: 1, y: 1)?.alphaComponent ?? 1, 0, accuracy: 0.01, "corner is empty")
        let g = try XCTUnwrap(pixel(off, x: 9, y: 9)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(g.alphaComponent, 0.1, "off draws a dot too")
        XCTAssertEqual(g.redComponent, g.blueComponent, accuracy: 0.02, "off is grey, not blue")
    }

    private func pixel(_ img: NSImage, x: Int, y: Int) -> NSColor? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 18, pixelsHigh: 18, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
        NSGraphicsContext.restoreGraphicsState()
        return rep.colorAt(x: x, y: y)
    }
}
