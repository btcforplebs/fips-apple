import Foundation
import Network

/// Lets only real path changes through to the node (`FipsNodeNetworkChanged`).
///
/// `NWPathMonitor` re-sends an unchanged path every few seconds (LogePhone
/// 12-13, RESEARCH/FIPS_WARMUP_NONSTOP_2026_12_13.md), and each one used to
/// make the node re-check all its links. A path that looks the same as the
/// last one (`signature`) is now dropped.
final class PathChange {
    private let lock = NSLock()
    private var last: String?
    private var skipped = 0

    /// One path update. Returns how many repeats were dropped since the last
    /// real change when this one is real (run `poke`), or nil for a repeat.
    @discardableResult
    func handle(signature: String, poke: () -> Void) -> Int? {
        lock.lock()
        if signature == last {
            skipped += 1
            lock.unlock()
            return nil
        }
        last = signature
        let dropped = skipped
        skipped = 0
        lock.unlock()
        poke()
        return dropped
    }

    /// What counts as a change: status, the real interfaces (not the
    /// tunnel's own utun, type `.other`), cost flags and gateways.
    static func signature(of path: NWPath) -> String {
        let ifaces = path.availableInterfaces
            .filter { $0.type != .other }
            .map { "\($0.name):\($0.type)" }
        return [
            "\(path.status)",
            ifaces.joined(separator: ","),
            "exp=\(path.isExpensive)",
            "con=\(path.isConstrained)",
            "v4=\(path.supportsIPv4)",
            "v6=\(path.supportsIPv6)",
            path.gateways.map { "\($0)" }.sorted().joined(separator: ","),
        ].joined(separator: "|")
    }
}
