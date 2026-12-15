import Foundation
import NetworkExtension
import Network
import FipsNodeStatus
import FipsNodeSettings

enum TunnelSourceError: LocalizedError {
    case notConnected, timeout, permission, noNetwork, reply(String), stopped(String)
    var errorDescription: String? {
        switch self {
        case .notConnected: return "The node isn't running."
        case .timeout: return "The node took too long to answer."
        case .permission: return "FIPS needs the VPN permission to run. Allow it in the prompt, or in Settings > VPN."
        case .noNetwork: return "FIPS needs a network to start. Turn on Wi-Fi or Cellular Data, then turn FIPS on."
        case .reply(let s): return s
        case .stopped(let s): return s
        }
    }
}

/// Tao's StatusSource, answered by the tunnel extension over
/// sendProviderMessage, and the on/off switch over NETunnelProviderManager.
///
/// The VPN profile is saved only when the switch is first turned on, so the
/// first launch is: one switch, the system VPN prompt, FIPS on.
@MainActor
final class TunnelSource: StatusSource, FipsNodeEngine {
    private var manager: NETunnelProviderManager?
    /// The one profile load: every caller awaits the same task, so a status
    /// poll and turnOn at launch never see "no profile" and both make one (Tron).
    private var loadTask: Task<Void, Never>?
    private var lastLogged: NEVPNStatus?
    /// The node YAML the next start uses.
    private let yaml: () -> String

    init(yaml: @escaping () -> String) { self.yaml = yaml }

    // MARK: StatusSource

    func nodeStatusJSON() async throws -> Data {
        await loadIfNeeded()
        guard let c = manager?.connection else { return Data(#"{"running":false}"#.utf8) }
        if c.status != lastLogged {
            lastLogged = c.status
            var why = ""
            if c.status == .disconnected {
                do { try await c.fetchLastDisconnectError() } catch { why = " last error: \(error.localizedDescription)" }
            }
            Probe.log("vpn status \(c.status.rawValue)\(why)")
        }
        switch c.status {
        case .connected:
            let data = try await ask(TunnelRequest(kind: .status))
            Self.mirror(data)
            return data
        case .connecting, .disconnecting, .reasserting:
            return Data(#"{"running":false,"busy":true}"#.utf8)
        default:
            return Data(#"{"running":false}"#.utf8)
        }
    }

    func control(_ command: String) async throws -> Data {
        try await ask(TunnelRequest(kind: .control, command: command))
    }

    func logTail(maxLines: Int) async throws -> [String] {
        let data = try await ask(TunnelRequest(kind: .log, maxLines: maxLines))
        return try JSONDecoder().decode([String].self, from: data)
    }

    func memoryJSON() async throws -> Data? {
        try await ask(TunnelRequest(kind: .memory))
    }

    func setRunning(_ on: Bool) async throws {
        if on { try await turnOn() } else { try await turnOff() }
    }

    // MARK: Config

    /// Bring the saved YAML into the profile and, if the tunnel is up, restart
    /// it on that YAML (ConfigSync). Called on every saved edit and at launch,
    /// where a starter upgrade may have changed the YAML under a running tunnel.
    func configChanged() async {
        await ConfigSync.apply(yaml(), to: self)
    }

    /// Stop and start again, for a new node key.
    func restartIfRunning() async {
        await loadIfNeeded()
        guard manager?.connection.status == .connected else { return }
        try? await turnOff()
        try? await turnOn()
    }

    // MARK: Private

    /// The last status in Documents/last_status.json, so a dev can pull it
    /// with `devicectl device copy from` (no secrets: npub, address, counters).
    private static func mirror(_ data: Data) {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        try? data.write(to: dir.appendingPathComponent("last_status.json"), options: .atomic)
    }

    private func loadIfNeeded() async {
        if loadTask == nil { loadTask = Task { await load() } }
        await loadTask?.value
    }

    private func load() async {
        let all = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        let ours = all.filter { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == FipsNodeShared.tunnelBundle }
        // Two launches racing their first save can each make a profile; iOS
        // then lists several FIPS Nodes and only one is enabled. Keep that
        // one (or the first) and remove the rest, so there is only ever one.
        manager = ours.first(where: \.isEnabled) ?? ours.first
        var dropped = 0
        for m in ours where m !== manager {
            if (try? await m.removeFromPreferences()) != nil { dropped += 1 }
        }
        Probe.log("vpn profiles \(all.count), ours \(ours.count) dropped \(dropped), enabled=\(manager?.isEnabled.description ?? "none") onDemand=\(manager?.isOnDemandEnabled.description ?? "-")")
    }

    private func configure(_ m: NETunnelProviderManager) {
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = FipsNodeShared.tunnelBundle
        proto.serverAddress = "FIPS mesh"
        let y = yaml()
        proto.providerConfiguration = [FipsNodeShared.yamlKey: y, FipsNodeShared.inboundKey: InboundPeers.npubs(y)]
        m.protocolConfiguration = proto
        m.localizedDescription = "FIPS Node (beta)"
    }

    private func turnOn() async throws {
        // Last line of defence: never start on a config that advertises.
        if let rule = ConfigRules.problem(yaml()) { throw TunnelSourceError.reply(rule) }
        await loadIfNeeded()
        let m = manager ?? NETunnelProviderManager()
        configure(m)
        m.isEnabled = true
        // Keep the node up all day: iOS brings the tunnel back on any network.
        let rule = NEOnDemandRuleConnect()
        rule.interfaceTypeMatch = .any
        m.onDemandRules = [rule]
        m.isOnDemandEnabled = true
        do {
            try await m.saveToPreferences() // first time: the system VPN prompt
        } catch let e as NSError where e.domain == NEVPNErrorDomain && e.code == NEVPNError.configurationReadWriteFailed.rawValue {
            throw TunnelSourceError.permission
        }
        try await m.loadFromPreferences()
        manager = m
        if m.connection.status != .connected {
            // iOS/macOS refuse a VPN start with no network ("No network
            // available") and never launch the extension: say so up front.
            if await !Self.hasNetwork() { throw TunnelSourceError.noNetwork }
            try m.connection.startVPNTunnel()
        }
        try await wait(for: .connected, on: m)
    }

    private func turnOff() async throws {
        await loadIfNeeded()
        guard let m = manager else { return }
        m.isOnDemandEnabled = false
        try? await m.saveToPreferences()
        m.connection.stopVPNTunnel()
        try await wait(for: .disconnected, on: m)
    }

    /// Waits for the VPN status (FipsNodeStart can take up to ~30 s).
    private func wait(for target: NEVPNStatus, on m: NETunnelProviderManager) async throws {
        var sawProgress = false
        var polls = 0
        for _ in 0..<90 {
            let s = m.connection.status
            if s == target { return }
            if s == .connecting || s == .disconnecting || s == .reasserting { sawProgress = true }
            if target == .connected, sawProgress || polls >= 2, s == .disconnected || s == .invalid {
                var why = "The node stopped while starting."
                do { try await m.connection.fetchLastDisconnectError() } catch {
                    if Self.isNoNetwork(error) { throw TunnelSourceError.noNetwork }
                    why = error.localizedDescription
                }
                throw TunnelSourceError.stopped(why)
            }
            polls += 1
            try await Task.sleep(for: .milliseconds(500))
        }
        throw TunnelSourceError.timeout
    }

    /// The system's "VPN stopped because there was no network" error.
    nonisolated static func isNoNetwork(_ error: Error) -> Bool {
        let e = error as NSError
        return e.domain == NEVPNConnectionErrorDomain && e.code == NEVPNConnectionError.noNetworkAvailable.rawValue
    }

    /// One look at the current path: false only when nothing is up at all.
    nonisolated static func hasNetwork() async -> Bool {
        await withCheckedContinuation { cont in
            let monitor = NWPathMonitor()
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                cont.resume(returning: path.status != .unsatisfied)
            }
            monitor.start(queue: DispatchQueue(label: "fips.hasNetwork"))
        }
    }

    /// A raw app message to the tunnel (Nearby's own `{"nearby":…}` envelope,
    /// which the tunnel answers before its TunnelRequest handler).
    func sendRaw(_ msg: Data) async throws -> Data {
        await loadIfNeeded()
        guard let session = manager?.connection as? NETunnelProviderSession, session.status == .connected else {
            throw TunnelSourceError.notConnected
        }
        return try await withCheckedThrowingContinuation { cont in
            do {
                try session.sendProviderMessage(msg) { reply in
                    if let reply { cont.resume(returning: reply) } else { cont.resume(throwing: TunnelSourceError.timeout) }
                }
            } catch {
                cont.resume(throwing: error)
            }
        }
    }

    private func ask(_ req: TunnelRequest) async throws -> Data {
        await loadIfNeeded()
        guard let session = manager?.connection as? NETunnelProviderSession, session.status == .connected else {
            throw TunnelSourceError.notConnected
        }
        let msg = try JSONEncoder().encode(req)
        let data: Data = try await withCheckedThrowingContinuation { cont in
            do {
                try session.sendProviderMessage(msg) { reply in
                    if let reply { cont.resume(returning: reply) } else { cont.resume(throwing: TunnelSourceError.timeout) }
                }
            } catch {
                cont.resume(throwing: error)
            }
        }
        if let e = try? JSONDecoder().decode(TunnelErrorReply.self, from: data) {
            throw TunnelSourceError.reply(e.error)
        }
        return data
    }
}

/// Resumes a continuation exactly once from a callback that may fire again.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

extension TunnelSource: ConfigTarget {
    func profileYAML() async -> String? {
        await loadIfNeeded()
        guard let m = manager else { return nil } // no profile yet: the first start writes it
        return (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[FipsNodeShared.yamlKey] as? String ?? ""
    }

    func tunnelRunning() async -> Bool {
        await loadIfNeeded()
        switch manager?.connection.status {
        case .connected, .connecting, .reasserting: return true
        default: return false
        }
    }

    func saveProfile(_ yaml: String) async {
        guard let m = manager else { return }
        configure(m) // reads yaml(), the same saved YAML
        try? await m.saveToPreferences()
    }

    func restartTunnel() async {
        try? await turnOff()
        try? await turnOn()
    }
}
