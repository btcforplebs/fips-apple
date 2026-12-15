#if DEBUG
import Foundation
import FipsNodeStatus
import FipsNodeSettings
import FipsNodeNearby

/// `-waysDemo YES` (Debug only): a running node with one peer on every way,
/// each with its paths, so the simulator (no tunnel) can show Home, Peers and
/// Ways to connect filled in.
struct WaysDemoSource: StatusSource {
    func nodeStatusJSON() async throws -> Data {
        Data(#"{"running":true,"npub":"npub1ted0demo4xq9w8fh6m2l7kz3a5r0yv8n2c4ks7u9t6wq3e5x8pd2s6hjf","uptime_s":4754}"#.utf8)
    }

    func control(_ command: String) async throws -> Data {
        if command == BridgeAppBook.command {
            // Two apps that named themselves and one that didn't.
            let now = Date().timeIntervalSince1970
            return Data(#"{"apps":[{"name":"Nostr Vault","first_seen":\#(now - 3 * 3600),"last_seen":\#(now - 4)},{"name":"media.loge.dtcevents","first_seen":\#(now - 26 * 3600),"last_seen":\#(now - 40 * 60)},{"name":"","first_seen":\#(now - 5 * 86400),"last_seen":\#(now - 2 * 86400)}]}"#.utf8)
        }
        if command == MeshSize.command { return Data(#"{"estimated_mesh_size":870}"#.utf8) }
        guard command == StatusSourceCommand.peers else { return Data("{}".utf8) }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        func path(_ type: String, _ inst: String, _ addr: String, _ state: String, _ active: Bool,
                  _ rtt: Int?, _ etx: Double, _ score: Double?) -> String {
            #"{"transport_type":"\#(type)","transport":"\#(inst)","addr":"\#(addr)","state":"\#(state)","active":\#(active),"role":"normal","min_rtt_ms":\#(rtt.map(String.init) ?? "null"),"rtt_samples":12,"etx":\#(etx),"score":\#(score.map { String($0) } ?? "null")}"#
        }
        func peer(_ addr: String, _ npub: String, _ ta: String, _ rtt: Double, _ tx: Int, _ rx: Int,
                  _ c: String = "connected", name: String = "", upMin: UInt64 = 12, paths: [String]) -> String {
            #"{"node_addr":"\#(addr)","npub":"\#(npub)","display_name":"\#(name)","connectivity":"\#(c)","transport_type":"udp","transport_addr":"\#(ta)","authenticated_at_ms":\#(now - upMin * 60_000),"last_seen_ms":\#(now - 2_000),"stats":{"bytes_sent":\#(tx),"bytes_recv":\#(rx)},"mmp":{"srtt_ms":\#(rtt)},"paths":[\#(paths.joined(separator: ","))]}"#
        }
        let drop = PublicNodes.middle?.npub ?? ""
        let pub = PublicBootstrap.recommended.map(\.npub)
        let peers = [
            peer("a1", "npub1lanx7mac0demo9a8sd7f6g5h4j3k2l1qwertyuiopzxcvbnm0lan", "192.168.1.42:4871", 4.2, 182_000, 240_500,
                 name: "Logen's Mac", upMin: 38, paths: [
                    path("udp", "udp", "192.168.1.42:4871", "live", true, 4, 1.0, 1.02),
                    path("udp", "udp", "162.243.8.222:2121", "live", false, 91, 1.05, 1.61),
                 ]),
            peer("a2", "npub1blex4pad0demo8s7d6f5g4h3j2k1l0qazwsxedcrfvtgbyhn0ble", "[::1]:42117", 49, 21_300, 18_900,
                 name: "LogePad", upMin: 6, paths: [
                    path("ble", "ble", "[::1]:42117", "live", true, 46, 1.1, 1.46),
                    path("udp", "udp", "[fe80::1c2a:8ff]:4871", "dead", false, nil, 0, nil),
                 ]),
            peer("a3", pub[1], "23.182.128.74:2121", 88, 1_240_000, 3_910_000, upMin: 75, paths: [
                path("udp", "udp", "23.182.128.74:2121", "live", true, 86, 1.0, 1.31),
                path("tcp", "tcp", "23.182.128.74:443", "live", false, 102, 1.0, 1.52),
            ]),
            peer("a4", pub[6], "203.0.113.9:2121", 131, 410_000, 902_000, "stale", upMin: 75, paths: [
                path("udp", "udp", "203.0.113.9:2121", "suspect", false, 131, 1.8, 2.4),
            ]),
            peer("a5", drop, "162.243.8.222:2121", 87, 2_400_000, 7_100_000, upMin: 79, paths: [
                path("udp", "udp", "162.243.8.222:2121", "live", true, 85, 1.0, 1.29),
            ]),
        ].joined(separator: ",")
        return Data(#"{"peers":[\#(peers)]}"#.utf8)
    }

    func logTail(maxLines: Int) async throws -> [String] { [] }
    func setRunning(_ on: Bool) async throws {}
}
#endif
