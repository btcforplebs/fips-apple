import XCTest
@testable import FipsNodeApp

/// Only a real path change pokes the node; a repeat of the same path does not.
final class PathChangeTests: XCTestCase {
    private let change = PathChange()
    private var pokes = 0

    @discardableResult
    private func update(_ signature: String) -> Int? {
        change.handle(signature: signature, poke: { pokes += 1 })
    }

    func testTheFirstPathPokes() {
        XCTAssertEqual(update("wifi"), 0)
        XCTAssertEqual(pokes, 1)
    }

    /// LogePhone 12-13: iOS re-sent the same path every few seconds.
    func testTheSamePathAgainDoesNotPoke() {
        update("wifi")
        for _ in 0..<20 { XCTAssertNil(update("wifi")) }
        XCTAssertEqual(pokes, 1)
    }

    func testARealChangePokesAndCountsTheDroppedRepeats() {
        update("wifi")
        update("wifi")
        update("wifi")
        XCTAssertEqual(update("none"), 2, "two repeats dropped before the change")
        XCTAssertEqual(update("wifi"), 0, "going back is a real change")
        XCTAssertEqual(pokes, 3)
    }
}
