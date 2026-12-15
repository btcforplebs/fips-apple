import Foundation

/// Where Nearby's log lines go. The tunnel points it at its log ring.
public enum NearbyLog {
    nonisolated(unsafe) public static var sink: ((String) -> Void)? = nil
    static func line(_ s: String) { (sink ?? { NSLog("%@", $0) })("[Nearby] " + s) }
}

/// Find phones nearby, inside the packet tunnel, next to the node.
///
/// Lives in the tunnel, not the app, so it runs as long as the node does (the
/// app is suspended off screen; NV's in-app NearbyLink needed both apps open).
/// Two lanes: AWDL (off by default, no app switch yet) and the LAN (same
/// Wi-Fi or hotspot, on by default like fips-android). The app's switches set
/// them over sendProviderMessage (NearbyWire) and the tunnel keeps the choice
/// in its own defaults.
///
/// Advertises on the local link only (Bonjour `_fips._udp`, TXT = mesh npub +
/// v + scope). Nothing is posted on relays and no IP goes in the advert.
public final class NearbyService: @unchecked Sendable {
    /// AWDL (no app switch yet; off by default).
    public static let enabledKey = "nearby.enabled"
    /// The LAN lane: same Wi-Fi or hotspot. On by default, like fips-android.
    public static let lanKey = "nearby.lan"

    /// The LAN switch as stored, on when never set.
    public static func lanEnabled(_ d: UserDefaults) -> Bool { d.object(forKey: lanKey) as? Bool ?? true }

    private let core: NearbyCore
    private let defaults: UserDefaults
    private let q = DispatchQueue(label: "nearby.service")
    private var timer: DispatchSourceTimer?
    private var nodeUp = false
    private let lock = NSLock()
    private var snapshot = NearbyReply(enabled: false, state: .off, peers: [])

    public init(node: NearbyNode, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        core = NearbyCore(engine: FipsNodeEngine(node: node))
        snapshot.enabled = defaults.bool(forKey: Self.enabledKey)
        snapshot.lan = Self.lanEnabled(defaults)
        core.publish = { [weak self] state, peers in
            guard let self else { return }
            self.lock.lock()
            self.snapshot.state = state
            self.snapshot.peers = peers
            self.lock.unlock()
        }
    }

    public var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    public var isLANEnabled: Bool { Self.lanEnabled(defaults) }
    var lanes: NearbyLanes { NearbyLanes(awdl: isEnabled, lan: isLANEnabled) }

    /// Call once the node is up (after FipsNodeStart returns 0).
    public func nodeStarted() { q.async { self.nodeUp = true; self.follow() } }

    /// Call before FipsNodeStop.
    public func nodeStopped() { q.sync { self.nodeUp = false; self.follow() } }

    public func setEnabled(_ on: Bool) {
        defaults.set(on, forKey: Self.enabledKey)
        lock.lock(); snapshot.enabled = on; lock.unlock()
        q.async { self.follow() }
    }

    public func setLANEnabled(_ on: Bool) {
        defaults.set(on, forKey: Self.lanKey)
        lock.lock(); snapshot.lan = on; lock.unlock()
        q.async { self.follow() }
    }

    public func status() -> NearbyReply {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    /// A Nearby app message: answers it and returns true. Anything else
    /// returns false untouched, for the tunnel's own handler.
    public func handle(_ message: Data, reply: ((Data?) -> Void)?) -> Bool {
        guard let req = NearbyRequest.decode(message) else { return false }
        if let on = req.nearby.set { setEnabled(on) }
        if let on = req.nearby.lan { setLANEnabled(on) }
        reply?(try? JSONEncoder().encode(status()))
        return true
    }

    /// Ticks every 2 s while a lane is on and the node runs; one last tick
    /// tears the radio down otherwise. Each tick reads the switches, so a flip
    /// rebuilds the radio for the new lanes.
    private func follow() {
        let want = lanes.any && nodeUp
        if want, timer == nil {
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now(), repeating: 2)
            t.setEventHandler { [weak self] in guard let self else { return }; self.core.tick(lanes: self.lanes) }
            t.resume()
            timer = t
        } else if !want {
            timer?.cancel()
            timer = nil
            core.tick(lanes: NearbyLanes(awdl: false, lan: false))
            if lanes.any {
                lock.lock(); snapshot.state = .waitingForNode; snapshot.peers = []; lock.unlock()
            }
        }
    }
}
