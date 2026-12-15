import XCTest
@testable import FipsNodeNearby

/// `stream`: the bridge hands an app the node's one-use port, token and proof.
final class BridgeStreamTests: XCTestCase {
    let npub = "npub1lqycjfwp2qwww7lhjsc4w3xnvzup2w8vy25wt56w0egm7ga5vv9sluz3wc"

    func testParse() {
        func j(_ s: String) -> Data { Data(s.utf8) }
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"stream","npub":"\#(npub)","port":5900}"#)), .stream(npub: npub, port: 5900))
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"stream","npub":"\#(npub).fips","port":5900}"#)), .stream(npub: npub, port: 5900))
        XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"stream","npub":"npub1nope","port":5900}"#)), .badName)
        for bad in ["0", "65536", "true", #""5900""#] {
            XCTAssertEqual(BridgeControl.parse(j(#"{"v":1,"op":"stream","npub":"\#(npub)","port":\#(bad)}"#)), .badPort(op: "stream"), bad)
        }
    }

    func service(port: UInt16, contractOnly: Bool, stream: ((String, UInt16) -> (rc: Int32, text: String))?) -> BridgeControlService {
        BridgeControlService(node: NearbyNode(statusJSON: { Data(#"{"running":true}"#.utf8) }, control: { _, _, _ in (-1, "") },
                                              stream: stream), port: port, contractOnly: contractOnly)
    }

    func json(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }

    func testOfferIsPassedThroughOnBothBridges() throws {
        for (i, contractOnly) in [false, true].enumerated() {
            let asked = NSMutableArray()
            let svc = service(port: 44270 + UInt16(i), contractOnly: contractOnly) { n, p in
                asked.add("\(n):\(p)")
                return (0, #"{"port":41234,"token":"aa","proof":"bb"}"#)
            }
            svc.start(); defer { svc.stop() }
            Thread.sleep(forTimeInterval: 0.2)
            let r = json(try BridgeClient(port: 44270 + UInt16(i), timeout: 2, app: "FIPS VNC")
                .ask(#"{"v":1,"op":"stream","npub":"\#(npub)","port":5900}"#))
            XCTAssertEqual(r["ok"] as? String, "stream")
            XCTAssertEqual(r["local"] as? Int, 41234)
            XCTAssertEqual(r["token"] as? String, "aa")
            XCTAssertEqual(r["proof"] as? String, "bb")
            XCTAssertEqual(asked as? [String], ["\(npub):5900"])
        }
    }

    func testRefusalsAreErrorsNotOffers() throws {
        let svc = service(port: 44272, contractOnly: false) { _, _ in (-3, "") }
        svc.start(); defer { svc.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let r = json(try BridgeClient(port: 44272, timeout: 2).ask(#"{"v":1,"op":"stream","npub":"\#(npub)","port":5900}"#))
        XCTAssertEqual(r["error"] as? String, "not_connected")
        XCTAssertNil(r["token"])

        let none = service(port: 44273, contractOnly: false, stream: nil)
        none.start(); defer { none.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let u = json(try BridgeClient(port: 44273, timeout: 2).ask(#"{"v":1,"op":"stream","npub":"\#(npub)","port":5900}"#))
        XCTAssertEqual(u["error"] as? String, "unsupported")
    }
}
