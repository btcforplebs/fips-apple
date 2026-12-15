import NetworkExtension
import Foundation
import Network
import os
import FipsNode
import FipsNodeKeys
import FipsNodeNearby

// The FIPS node, in the packet tunnel. Shape from Ted's S0 spike
// (fips-node-ios-ted-s0, Tunnel/PacketTunnelProvider.swift): fd00::/8 route,
// MTU from the engine, NWPathMonitor -> FipsNodeNetworkChanged.

private func logLine(ctx: UnsafeMutableRawPointer?, line: UnsafePointer<CChar>?) {
    guard let line else { return }
    LogRing.shared.append(String(cString: line))
}

private func packetOut(ctx: UnsafeMutableRawPointer?, data: UnsafePointer<UInt8>?, len: Int) {
    guard let ctx, let data, len > 0 else { return }
    let provider = Unmanaged<PacketTunnelProvider>.fromOpaque(ctx).takeUnretainedValue()
    provider.packetFlow.writePackets([Data(bytes: data, count: len)], withProtocols: [NSNumber(value: AF_INET6)])
}

/// The last log lines, in memory only (the Details > Log screen reads them).
final class LogRing: @unchecked Sendable {
    static let shared = LogRing()
    private let lock = NSLock()
    private var lines: [String] = []
    private let cap = 1000
    func append(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(s)
        if lines.count > cap { lines.removeFirst(lines.count - cap) }
    }
    func tail(_ n: Int) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(lines.suffix(max(0, n)))
    }
}

/// Memory as iOS counts it for jetsam (Ted's stats keys).
func memorySnapshot() -> [String: Double] {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return [:] }
    let avail = os_proc_available_memory()
    return [
        "footprint_mb": Double(info.phys_footprint) / 1_048_576,
        "peak_mb": Double(info.ledger_phys_footprint_peak) / 1_048_576,
        "avail_mb": Double(avail) / 1_048_576,
        "limit_mb": Double(UInt64(info.phys_footprint) + UInt64(avail)) / 1_048_576,
    ]
}

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let log = Logger(subsystem: "com.havenapp.fipsnode", category: "tunnel")
    private let pathMonitor = NWPathMonitor()
    private let pathChange = PathChange()
    private let work = DispatchQueue(label: "fipsnode.control", qos: .utility, attributes: .concurrent)
    /// Find phones nearby (app/Nearby): off until the app's switch turns it on.
    private lazy var nearby = NearbyService(node: NearbyNode(
        statusJSON: { FipsNodeStatusJSON().map { p in defer { FipsNodeFreeString(p) }; return Data(String(cString: p).utf8) } },
        control: { cmd, params, ms in
            var out: UnsafeMutablePointer<CChar>?
            let rc = FipsNodeControl(cmd, params, ms, &out)
            defer { FipsNodeFreeString(out) }
            return (rc, out.map { String(cString: $0) } ?? "")
        }))

    /// Bridge port 127.0.0.1:4240 (app/Nearby BridgeControl): an app open on
    /// screen that carries the radio hop asks "who are you" and "dial this
    /// neighbour at my relay", so it links with no pasting and no backoff;
    /// an app that serves the mesh opens its port with `listen`.
    /// A `let`, not lazy: handleAppMessage and the start callback both reach it (Tron).
    private let bridge = BridgeControlService(node: NearbyNode(
        statusJSON: { FipsNodeStatusJSON().map { p in defer { FipsNodeFreeString(p) }; return Data(String(cString: p).utf8) } },
        control: { cmd, params, ms in
            var out: UnsafeMutablePointer<CChar>?
            let rc = FipsNodeControl(cmd, params, ms, &out)
            defer { FipsNodeFreeString(out) }
            return (rc, out.map { String(cString: $0) } ?? "")
        },
        // `listen` / `unlisten`: the listened ports to the inbound filter (BridgeListens).
        setListenPorts: { ports in ports.withUnsafeBufferPointer { FipsNodeSetListenPorts($0.baseAddress, $0.count) } },
        stream: { npub, port in
            var out: UnsafeMutablePointer<CChar>?
            let rc = FipsNodeStream(npub, port, &out)
            defer { FipsNodeFreeString(out) }
            return (rc, out.map { String(cString: $0) } ?? "")
        }))

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        FipsNodeSetLogCallback(logLine, nil, "info")
        let store = NodeKeyStore(accessGroup: FipsNodeShared.keyAccessGroup)
        let key: NodeKey
        do {
            // The app makes the key on first run; the tunnel never does.
            guard let k = try store.load() else {
                return fail(completionHandler, "No node key yet. Open FIPS Node once.")
            }
            key = k
        } catch {
            return fail(completionHandler, "Can't read the node key: \(error.localizedDescription)")
        }
        let conf = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration ?? [:]
        // Plus the non-accepting `radio` UDP instance for the app's Bluetooth
        // lane (app/Radio), and who may open flows to the phone (none unless
        // the app said); neither is written back to the user's config.
        let yaml = InboundYAML.inject(
            RadioTransportYAML.inject(conf[FipsNodeShared.yamlKey] as? String ?? ""),
            npubs: conf[FipsNodeShared.inboundKey] as? [String] ?? [])
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        // FipsNodeStart blocks until the node is up (up to ~30 s).
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var err: UnsafeMutablePointer<CChar>?
            let rc = key.withEngineNsec { FipsNodeStart($0, yaml, packetOut, ctx, &err) }
            guard rc == 0 else {
                let msg = err.map { String(cString: $0) } ?? "rc \(rc)"
                FipsNodeFreeString(err)
                return self.fail(completionHandler, "The node would not start: \(msg)")
            }
            self.startPathMonitor()
            let st = Self.statusDict()
            let address = st["address"] as? String ?? "fd00::1"
            let mtu = TunnelNetworkSettings.mtu
            let settings = TunnelNetworkSettings.make(status: st, dns: true)
            self.setTunnelNetworkSettings(settings) { err in
                if let err {
                    FipsNodeStop()
                    return self.fail(completionHandler, "Tunnel settings failed: \(err.localizedDescription)")
                }
                self.log.notice("started \(address, privacy: .public) mtu \(mtu)")
                self.readLoop()
                completionHandler(nil)
                NearbyLog.sink = { LogRing.shared.append($0) }
                self.nearby.nodeStarted()
                self.bridge.start()
            }
        }
    }

    private func fail(_ done: @escaping (Error?) -> Void, _ msg: String) {
        log.error("\(msg, privacy: .public)")
        LogRing.shared.append(msg)
        done(NSError(domain: "fipsnode", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]))
    }

    static func statusDict() -> [String: Any] {
        guard let p = FipsNodeStatusJSON() else { return [:] }
        defer { FipsNodeFreeString(p) }
        return (try? JSONSerialization.jsonObject(with: Data(String(cString: p).utf8))) as? [String: Any] ?? [:]
    }

    private func startPathMonitor() {
        // On a real change the node re-checks its links now, not at its next
        // poll. A repeat of the same path is dropped (PathChange).
        pathMonitor.pathUpdateHandler = { [pathChange, log] path in
            let sig = PathChange.signature(of: path)
            if let dropped = pathChange.handle(signature: sig, poke: { FipsNodeNetworkChanged() }) {
                log.notice("path change \(sig, privacy: .public), \(dropped) repeats dropped before it")
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }

    private func readLoop() {
        packetFlow.readPackets { [weak self] packets, _ in
            for p in packets {
                p.withUnsafeBytes { raw in
                    if let b = raw.bindMemory(to: UInt8.self).baseAddress { _ = FipsNodeSendPacket(b, p.count) }
                }
            }
            self?.readLoop()
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        log.notice("stop reason \(reason.rawValue)")
        pathMonitor.cancel()
        nearby.nodeStopped()
        bridge.stop()
        FipsNodeStop()
        completionHandler()
    }

    /// The app's StatusSource: one request per message (Shared.swift).
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        if nearby.handle(messageData, reply: completionHandler) { return }
        guard let req = try? JSONDecoder().decode(TunnelRequest.self, from: messageData) else {
            completionHandler?(Self.errorReply("bad request")); return
        }
        switch req.kind {
        case .status:
            guard let p = FipsNodeStatusJSON() else { completionHandler?(Self.errorReply("no status")); return }
            defer { FipsNodeFreeString(p) }
            completionHandler?(Data(String(cString: p).utf8))
        case .memory:
            completionHandler?(try? JSONSerialization.data(withJSONObject: memorySnapshot()))
        case .log:
            let lines = LogRing.shared.tail(req.maxLines ?? 200)
            completionHandler?(try? JSONEncoder().encode(lines))
        case .control where req.command == BridgeAppBook.command:
            // Answered here, not by the engine: who has said hello on 4240.
            completionHandler?(bridge.appsJSON())
        case .control:
            // Only show_* reads from the app; FipsNodeControl blocks, so off this queue.
            guard let cmd = req.command, cmd.hasPrefix("show_") else {
                completionHandler?(Self.errorReply("not allowed")); return
            }
            work.async {
                var out: UnsafeMutablePointer<CChar>?
                let rc = FipsNodeControl(cmd, nil, 3000, &out)
                let txt = out.map { String(cString: $0) } ?? ""
                FipsNodeFreeString(out)
                completionHandler?(rc == 0 ? Data(txt.utf8) : Self.errorReply(txt.isEmpty ? "rc \(rc)" : txt))
            }
        }
    }

    static func errorReply(_ msg: String) -> Data {
        (try? JSONEncoder().encode(TunnelErrorReply(error: msg))) ?? Data()
    }
}
