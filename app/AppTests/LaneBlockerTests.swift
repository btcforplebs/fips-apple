import XCTest
@testable import FipsNodeApp

/// "What is stopping this lane": which radio state shows which card, and on
/// which lane.
final class LaneBlockerTests: XCTestCase {
    func testBluetoothStateToCard() {
        XCTAssertEqual(LaneBlocker.bluetooth(on: true, state: "off"), .bluetoothOff)
        XCTAssertEqual(LaneBlocker.bluetooth(on: true, state: "unauthorized"), .bluetoothNotAllowed)
        for s in ["on", "unknown", "resetting", "unsupported", ""] {
            XCTAssertNil(LaneBlocker.bluetooth(on: true, state: s), "no card for \(s)")
        }
    }

    func testSwitchedOffLaneIsNotBlocked() {
        XCTAssertNil(LaneBlocker.bluetooth(on: false, state: "off"))
        XCTAssertNil(LaneBlocker.bluetooth(on: false, state: "unauthorized"))
        XCTAssertNil(LaneBlocker.lan(on: false, localNetworkDenied: true))
    }

    func testLocalNetworkToCard() {
        XCTAssertEqual(LaneBlocker.lan(on: true, localNetworkDenied: true), .localNetworkDenied)
        XCTAssertNil(LaneBlocker.lan(on: true, localNetworkDenied: false))
    }

    func testEachCardSitsOnTheLaneItBlocks() {
        XCTAssertEqual(LaneBlocker.bluetoothOff.way, .bluetooth)
        XCTAssertEqual(LaneBlocker.bluetoothNotAllowed.way, .bluetooth)
        XCTAssertEqual(LaneBlocker.localNetworkDenied.way, .lan)
    }

    func testEveryCardIsOneLinePlusWhatToTap() {
        for b in LaneBlocker.allCases {
            XCTAssertFalse(b.text.isEmpty); XCTAssertFalse(b.text.contains("\n"))
            XCTAssertFalse(b.fix.isEmpty); XCTAssertFalse(b.fix.contains("\n"))
        }
        // Only the permissions have a switch in the app's own Settings page.
        XCTAssertFalse(LaneBlocker.bluetoothOff.opensSettings)
        XCTAssertTrue(LaneBlocker.bluetoothNotAllowed.opensSettings)
        XCTAssertTrue(LaneBlocker.localNetworkDenied.opensSettings)
        XCTAssertTrue(LaneBlocker.localNetworkDenied.fix.contains("Local Network"))
    }
}
