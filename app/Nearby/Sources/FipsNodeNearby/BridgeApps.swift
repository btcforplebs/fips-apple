import Foundation

/// An app that has talked to the bridge port (127.0.0.1:4240), for Home's
/// "Apps using this node", after fips-android's Apps screen.
///
/// Any request may carry an optional `"app":"<name or bundle id>"`; the node
/// never checks it (anything on the phone can reach 127.0.0.1), so it is the
/// app's own claim, shown as given. A request without it is "" (unnamed).
public struct BridgeApp: Codable, Equatable, Sendable {
    public var name: String
    /// Unix seconds.
    public var firstSeen: Double
    public var lastSeen: Double

    public init(name: String, firstSeen: Double, lastSeen: Double) {
        self.name = name
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
    }

    enum CodingKeys: String, CodingKey {
        case name
        case firstSeen = "first_seen"
        case lastSeen = "last_seen"
    }
}

/// The tunnel's list for this run (pure, tested): one row per name, at most
/// `maxApps`, the longest-quiet dropped first, so a flood of made-up names
/// costs a fixed amount of memory.
public struct BridgeAppLog: Equatable {
    public static let maxApps = 32
    public static let maxName = 64

    public private(set) var apps: [String: BridgeApp] = [:]

    public init() {}

    /// The `app` field of a request, cleaned: trimmed, control characters
    /// out, at most `maxName` characters; "" when absent or empty.
    public static func name(_ raw: Any?) -> String {
        guard let s = raw as? String else { return "" }
        let clean = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
        }))
        return String(clean.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxName))
    }

    public mutating func record(_ name: String, now: Date) {
        let t = now.timeIntervalSince1970
        if var a = apps[name] {
            a.lastSeen = max(a.lastSeen, t)
            apps[name] = a
            return
        }
        if apps.count >= Self.maxApps, let oldest = apps.values.min(by: { $0.lastSeen < $1.lastSeen }) {
            apps[oldest.name] = nil
        }
        apps[name] = BridgeApp(name: name, firstSeen: t, lastSeen: t)
    }

    /// Named apps first, then newest first.
    public var sorted: [BridgeApp] { BridgeAppBook.sorted(Array(apps.values)) }

    /// `{"apps":[…]}`, the tunnel's answer to the app's `show_bridge_apps`.
    public func json() -> Data {
        (try? JSONEncoder().encode(BridgeAppBook.Reply(apps: sorted))) ?? Data(#"{"apps":[]}"#.utf8)
    }
}

/// The app's side: the tunnel forgets its list when it stops, so the app
/// keeps a book of every app seen, merged on each read (pure, tested).
public enum BridgeAppBook {
    public static let defaultsKey = "fipsNode.bridgeApps"
    /// The app-side command, answered by the tunnel itself (never sent to the engine).
    public static let command = "show_bridge_apps"

    struct Reply: Codable { var apps: [BridgeApp] }

    public static func parse(_ d: Data) -> [BridgeApp]? {
        (try? JSONDecoder().decode(Reply.self, from: d))?.apps
    }

    /// Rows not seen for this long leave the book.
    public static let maxAge: TimeInterval = 30 * 86_400
    /// A memory bound only, well above a run's 32: a burst of made-up names
    /// can't push a real app out of the book (Tron); age does that.
    public static let maxApps = 512

    /// One row per name: the earliest first-seen, the latest last-seen.
    /// Named apps first, then newest first; rows quiet for `maxAge` dropped; at most `maxApps`.
    public static func merge(_ book: [BridgeApp], _ seen: [BridgeApp], now: Date = Date()) -> [BridgeApp] {
        var by: [String: BridgeApp] = [:]
        for a in book + seen {
            if var b = by[a.name] {
                b.firstSeen = min(b.firstSeen, a.firstSeen)
                b.lastSeen = max(b.lastSeen, a.lastSeen)
                by[a.name] = b
            } else {
                by[a.name] = a
            }
        }
        let fresh = by.values.filter { now.timeIntervalSince1970 - $0.lastSeen < maxAge }
        return Array(sorted(fresh).prefix(maxApps))
    }

    /// Named apps above the unnamed row, so a real name is never pushed
    /// under "Unnamed app" by chattier traffic; newest first within each.
    static func sorted(_ a: [BridgeApp]) -> [BridgeApp] {
        a.sorted {
            if $0.name.isEmpty != $1.name.isEmpty { return !$0.name.isEmpty }
            return $0.lastSeen != $1.lastSeen ? $0.lastSeen > $1.lastSeen : $0.name < $1.name
        }
    }

    public static func load(_ d: UserDefaults = .standard) -> [BridgeApp] {
        d.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([BridgeApp].self, from: $0) } ?? []
    }

    public static func save(_ apps: [BridgeApp], _ d: UserDefaults = .standard) {
        d.set(try? JSONEncoder().encode(apps), forKey: defaultsKey)
    }
}
