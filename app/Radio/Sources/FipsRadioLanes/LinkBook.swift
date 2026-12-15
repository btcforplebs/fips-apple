import Foundation

/// The lane's sessions and the rules for keeping them (pure; tested).
///
/// - At most `maxLinks` sessions at once (BLE adapters hold few links; the
///   mesh routes past them).
/// - One link per peer key. When both sides dialed (one outbound and one
///   inbound session for the same key), upstream's rule picks: the OUTBOUND
///   link of the side with the smaller node address survives. Same
///   direction twice: the older one stays.
/// - A claimed key is only a claim until the node confirms the peer over
///   that session (`PeerSession.confirmed`). A confirmed session is never
///   evicted by a newcomer claiming the same key (Tron M2); the lane closes
///   sessions the node never confirms.
/// - A kept session is linked to the node with `link(key)`, which makes the
///   relay and asks the node to dial; nil closes the session.
public final class LinkBook: @unchecked Sendable {
    public static let defaultMaxLinks = 4

    public let maxLinks: Int
    private let ourKey: [UInt8]
    private let link: (PeerSession, [UInt8], @escaping (EngineLink?) -> Void) -> Void
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: PeerSession] = [:]
    /// Sessions whose peer key is known and that were kept, by key.
    private var byKey: [[UInt8]: PeerSession] = [:]
    /// The owner's per-session end hook, set before `start()` so no close
    /// can slip past it (Tron S1).
    private var ended: [ObjectIdentifier: (String) -> Void] = [:]
    public var onChange: (() -> Void)?
    public var log: ((String) -> Void)?

    public init(ourKey: [UInt8], maxLinks: Int = LinkBook.defaultMaxLinks,
                link: @escaping (PeerSession, [UInt8], @escaping (EngineLink?) -> Void) -> Void) {
        self.ourKey = ourKey
        self.maxLinks = maxLinks
        self.link = link
    }

    public var count: Int { lock.lock(); defer { lock.unlock() }; return sessions.count }
    public var hasRoom: Bool { count < maxLinks }
    public var linkedNpubs: [String] {
        lock.lock(); defer { lock.unlock() }
        return byKey.values.filter { $0.confirmed }.compactMap(\.peerNpub).sorted()
    }

    /// Whether a link to this key is already kept.
    public func has(key: [UInt8]) -> Bool { lock.lock(); defer { lock.unlock() }; return byKey[key] != nil }

    /// Takes a new session (not started). False (and the session is closed)
    /// when the book is full.
    @discardableResult
    public func add(_ s: PeerSession, onEnded: ((String) -> Void)? = nil) -> Bool {
        lock.lock()
        guard sessions.count < maxLinks else { lock.unlock(); s.close("lane full"); onEnded?("lane full"); return false }
        sessions[ObjectIdentifier(s)] = s
        if let onEnded { ended[ObjectIdentifier(s)] = onEnded }
        lock.unlock()
        s.onIdentified = { [weak self] s, key in self?.identified(s, key) }
        s.onClosed = { [weak self] s, why in self?.closed(s, why) }
        s.start()
        onChange?()
        return true
    }

    public func closeAll(_ why: String) {
        lock.lock()
        let all = Array(sessions.values)
        lock.unlock()
        all.forEach { $0.close(why) }
    }

    /// Which of two sessions to the same key survives (upstream rule).
    static func keepNew(existing: PeerSession, new: PeerSession, ours: [UInt8], theirs: [UInt8]) -> Bool {
        guard !existing.confirmed, existing.direction != new.direction else { return false }
        let outboundWins = BLEWire.keepOutbound(ours: ours, theirs: theirs)
        return (new.direction == .outbound) == outboundWins
    }

    private func identified(_ s: PeerSession, _ key: [UInt8]) {
        lock.lock()
        var drop: PeerSession?
        if let old = byKey[key], old !== s {
            if Self.keepNew(existing: old, new: s, ours: ourKey, theirs: key) {
                drop = old
                byKey[key] = s
            } else {
                lock.unlock()
                log?("duplicate link to \(Self.short(Npub.encode(key))) dropped (\(s.direction.rawValue))")
                s.close("duplicate link")
                return
            }
        } else {
            byKey[key] = s
        }
        lock.unlock()
        drop?.close("duplicate link (tie-break)")
        link(s, key) { [weak self, weak s] l in
            guard let s else { l?.close(); return }
            if let l { s.attach(l); self?.log?("linked \(Self.short(s.peerNpub)) \(s.direction.rawValue) \(s.tag)") }
            else { s.close("node did not dial") }
            self?.onChange?()
        }
    }

    static func short(_ npub: String?) -> String { npub.map { String($0.prefix(14)) + "…" } ?? "?" }

    private func closed(_ s: PeerSession, _ why: String) {
        lock.lock()
        sessions[ObjectIdentifier(s)] = nil
        let hook = ended.removeValue(forKey: ObjectIdentifier(s))
        if let k = s.peerKey, byKey[k] === s { byKey[k] = nil }
        lock.unlock()
        hook?(why)
        log?("closed \(s.peerNpub.map { Self.short($0) } ?? s.tag) (\(why))")
        onChange?()
    }
}
