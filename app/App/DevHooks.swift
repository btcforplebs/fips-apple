import Foundation
import Network
import FipsNodeSettings

/// Developer launch arguments, for device tests driven from a Mac with
/// `devicectl device process launch ... -- -<key> <value>`. They do nothing
/// unless passed.
///
/// - `-addPeerLink 'fips:npub1…?udp=…'`: add (or refresh) that peer, the same
///   as Settings > Peers > Scan or Paste, then restart the node if it runs.
/// - `-probeTarget <fd… address> [-probePort 8080]`: every 10 s, an HTTP GET
///   to that mesh address through the tunnel; and while the app is open, an
///   HTTP listener on the same port so the peer can dial in. Lines go to
///   Documents/probe.log (pull with `devicectl device copy from`).
#if DEBUG
@MainActor
enum DevHooks {
    static func run(app: AppModel) {
        let d = UserDefaults.standard
        // `-resetConfig YES`: back to the v3 starter (no peers, not even the
        // droplet), for a fresh test pair.
        if d.bool(forKey: "resetConfig") {
            app.yaml = NodeConfig.starterYAMLv3
            Probe.log("resetConfig ok problem=\(app.configProblem ?? "none")")
            Task { await app.source?.restartIfRunning() }
        }
        if let link = d.string(forKey: "addPeerLink"), !link.isEmpty {
            do {
                let parsed = try PeerLink.parse(link)
                let store = ConfigStore(yaml: app.yaml)
                store.setPeers(parsed.merged(into: store.peers))
                app.yaml = store.yaml
                Probe.log("addPeerLink ok \(parsed.npub.prefix(16))… udp=\(parsed.udp) problem=\(app.configProblem ?? "none")")
                Task { await app.source?.restartIfRunning() }
            } catch {
                Probe.log("addPeerLink failed: \(error.localizedDescription)")
            }
        }
        // `-switchOn YES`: the same as tapping the big switch on.
        if d.bool(forKey: "switchOn") {
            Task {
                do { try await app.source?.setRunning(true); Probe.log("switchOn ok") }
                catch { Probe.log("switchOn failed: \(error.localizedDescription)") }
            }
        }
        // `-dumpPeers YES`: after 15 s, show_peers/show_links to Documents.
        if d.bool(forKey: "dumpPeers") {
            Task {
                try? await Task.sleep(for: .seconds(15))
                guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                for cmd in ["show_peers", "show_links"] {
                    let data = (try? await app.source?.control(cmd)) ?? Data("error".utf8)
                    try? data.write(to: dir.appendingPathComponent("\(cmd).json"))
                }
                Probe.log("dumpPeers done")
            }
        }
        if let target = d.string(forKey: "probeTarget"), !target.isEmpty {
            let port = d.integer(forKey: "probePort") == 0 ? 8080 : d.integer(forKey: "probePort")
            Probe.shared.start(target: target, port: UInt16(port))
        }
    }
}
#endif

/// Release keeps only `log`, as a no-op: no probe.log, no listener, no dialer.
final class Probe: @unchecked Sendable {
    static let shared = Probe()
    private var listener: NWListener?
    private var timer: Timer?

    static func log(_ s: String) {
        #if DEBUG
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("probe.log")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
        #endif
    }

    #if DEBUG

    @MainActor func start(target: String, port: UInt16) {
        do {
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
            l.stateUpdateHandler = { Probe.log("listener \($0)") }
            l.newConnectionHandler = { conn in
                Probe.log("INBOUND from \(conn.endpoint)")
                conn.start(queue: .global())
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    let req = data.flatMap { String(data: $0, encoding: .utf8) }?.split(separator: "\r\n").first ?? "-"
                    let body = "hello from FIPS Node on iPhone \(Date())\n"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                    Probe.log("INBOUND served: \(req)")
                }
            }
            l.start(queue: .global())
            listener = l
        } catch {
            Probe.log("listen failed: \(error)")
        }
        let dial = { Probe.dial(target: target, port: port) }
        dial()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in dial() }
    }

    static func dial(target: String, port: UInt16) {
        let started = Date()
        let conn = NWConnection(host: NWEndpoint.Host(target), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        conn.stateUpdateHandler = { st in
            switch st {
            case .ready:
                conn.send(content: Data("GET / HTTP/1.0\r\nHost: mesh\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, err in
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    let first = data.flatMap { String(data: $0, encoding: .utf8) }?.split(separator: "\r\n").first.map(String.init) ?? "err \(String(describing: err))"
                    Probe.log("OUTBOUND ok \(ms) ms: \(first)")
                    conn.cancel()
                }
            case .failed(let e):
                Probe.log("OUTBOUND failed: \(e)"); conn.cancel()
            case .waiting(let e):
                Probe.log("OUTBOUND waiting: \(e)"); conn.cancel()
            default: break
            }
        }
        conn.start(queue: .global())
    }
    #endif
}
