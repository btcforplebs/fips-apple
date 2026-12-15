import Foundation

/// The Mac's one extra on the shared Ways to connect page (app-common):
/// where devices on this network can dial it. A full node on one fixed UDP
/// port, so a phone can add it by hand on its Peers page; the LAN switch
/// finds it without that. Pure, so it is tested.
enum MacWays {
    static func lanNote(port: Int?, hosts: [String]) -> String {
        guard let port else { return "This Mac has no fixed UDP port, so it can only be found, not added by hand." }
        guard !hosts.isEmpty else { return "No Wi-Fi or Ethernet address: connect this Mac to a network." }
        return "This Mac listens at \(hosts.map { "\($0):\(port)" }.joined(separator: ", ")). Add it by hand on another device's Peers page if the LAN switch is off there."
    }
}

/// This Mac's private IPv4 addresses on its LAN interfaces (Wi-Fi and
/// Ethernet). VPN, bridge and loopback addresses are left out: devices on
/// the same Wi-Fi dial these.
enum LANAddresses {
    static func current() -> [String] {
        var out: [(String, String)] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if isPrivate(ip) { out.append((name, ip)) }
        }
        // en0 (usually Wi-Fi) first, then the rest, no repeats.
        var seen = Set<String>()
        return out.sorted { ($0.0 == "en0" ? 0 : 1, $0.0) < ($1.0 == "en0" ? 0 : 1, $1.0) }
            .map(\.1).filter { seen.insert($0).inserted }
    }

    static func isPrivate(_ ip: String) -> Bool {
        let o = ip.split(separator: ".").compactMap { Int($0) }
        guard o.count == 4 else { return false }
        return o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 192 && o[1] == 168)
    }
}
