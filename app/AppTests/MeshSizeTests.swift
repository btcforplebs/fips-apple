import XCTest
@testable import FipsNodeApp

/// Home's "Mesh: ~870 nodes": show_status's estimated_mesh_size.
final class MeshSizeTests: XCTestCase {
    private func parse(_ s: String) -> UInt64? { MeshSize.parse(Data(s.utf8)) }

    func testReadsBareAndEnvelope() {
        XCTAssertEqual(parse(#"{"estimated_mesh_size":870,"peer_count":4}"#), 870)
        XCTAssertEqual(parse(#"{"status":"ok","data":{"estimated_mesh_size":17}}"#), 17)
    }

    func testNoGuessIsNoLine() {
        XCTAssertNil(parse(#"{"estimated_mesh_size":null}"#))
        XCTAssertNil(parse(#"{"peer_count":4}"#))
        XCTAssertNil(parse(#"{"estimated_mesh_size":true}"#))
        XCTAssertNil(parse(#"{"estimated_mesh_size":-3}"#))
        XCTAssertNil(parse("not json"))
    }

    func testWording() {
        XCTAssertEqual(MeshSize.line(870), "Mesh: ~870 nodes")
        XCTAssertEqual(MeshSize.line(1), "Mesh: ~1 node")
    }
}
