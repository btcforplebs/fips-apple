import Foundation

/// A byte stream to one radio peer (an L2CAP channel; a fake in tests).
public protocol ByteChannel: AnyObject {
    /// Stream bytes as they arrive. Set before `open()`.
    var onBytes: ((Data) -> Void)? { get set }
    /// The channel ended (peer closed, radio gone, error). Called once.
    var onClosed: (() -> Void)? { get set }
    func open()
    func write(_ d: Data)
    func close()
}

/// Where a peer's packets go: the node, through a `RadioRelay`.
public protocol EngineLink: AnyObject {
    var onFromEngine: ((Data) -> Void)? { get set }
    func toEngine(_ packet: Data)
    func close()
}

extension RadioRelay: EngineLink {}

/// One BLE link to a peer, on the FIPS BLE wire:
/// 1. both sides write `[0x00][pubkey:32]`; read exactly 33 bytes back
///    (5 s), then
/// 2. stream bytes are split into FMP packets, one datagram each to the
///    node; each datagram from the node is written whole to the stream.
///
/// Thread-safe: every entry point takes the lock; callbacks run unlocked.
public final class PeerSession: @unchecked Sendable {
    public enum Direction: String, Sendable { case outbound, inbound }
    public enum State: Equatable, Sendable { case exchanging, identified, linked, closed }

    public let direction: Direction
    public let tag: String
    public private(set) var peerKey: [UInt8]?
    public var peerNpub: String? { peerKey.flatMap(Npub.encode) }

    /// The peer's key arrived. The owner decides whether to keep the link and
    /// calls `attach` (or `close`).
    public var onIdentified: ((PeerSession, [UInt8]) -> Void)?
    /// The session ended, for any reason. Called once.
    public var onClosed: ((PeerSession, String) -> Void)?

    private let channel: ByteChannel
    private let ourKey: [UInt8]
    private let lock = NSLock()
    private var state_: State = .exchanging
    private var exchangeBuf = Data()
    private var deframer: FMPDeframer
    private var pending: [Data] = []
    private var link: EngineLink?
    private var timer: DispatchSourceTimer?
    public private(set) var packetsIn = 0
    public private(set) var packetsOut = 0

    /// Packets kept between identification and `attach` (beyond: dropped;
    /// FIPS retries handshakes).
    static let maxPending = 16

    public var state: State { lock.lock(); defer { lock.unlock() }; return state_ }

    /// The node confirmed it: `npub` is an authenticated peer over this
    /// session's relay. Only then is the claimed key believed (Tron M2).
    public var confirmed: Bool { lock.lock(); defer { lock.unlock() }; return confirmed_ }
    private var confirmed_ = false
    public func markConfirmed() { lock.lock(); if state_ == .linked { confirmed_ = true }; lock.unlock() }

    public init(channel: ByteChannel, direction: Direction, ourKey: [UInt8], tag: String,
                maxPacket: Int = 1500, timeout: TimeInterval = BLEWire.exchangeTimeout,
                timerQueue: DispatchQueue = .global(qos: .utility)) {
        self.channel = channel
        self.direction = direction
        self.ourKey = ourKey
        self.tag = tag
        self.deframer = FMPDeframer(maxPacket: maxPacket)
        self.timeout = timeout
        self.timerQueue = timerQueue
        channel.onBytes = { [weak self] d in self?.received(d) }
        channel.onClosed = { [weak self] in self?.finish("channel closed") }
    }

    private let timeout: TimeInterval
    private let timerQueue: DispatchQueue

    /// Opens the channel, writes our exchange message and starts the timer.
    public func start() {
        guard let msg = BLEWire.exchangeMessage(pubkey: ourKey) else { close("bad local key"); return }
        let t = DispatchSource.makeTimerSource(queue: timerQueue)
        t.schedule(deadline: .now() + timeout)
        t.setEventHandler { [weak self] in
            guard let self, self.state == .exchanging else { return }
            self.close("pubkey exchange timed out")
        }
        lock.lock(); timer = t; lock.unlock()
        t.resume()
        channel.open()
        channel.write(msg)
    }

    /// Hands the session its node link; queued packets go first.
    public func attach(_ l: EngineLink) {
        lock.lock()
        guard state_ == .identified else { lock.unlock(); l.close(); return }
        state_ = .linked
        link = l
        let q = pending; pending = []
        lock.unlock()
        l.onFromEngine = { [weak self] d in self?.fromEngine(d) }
        q.forEach { l.toEngine($0) }
    }

    public func close(_ why: String) { finish(why) }

    private func fromEngine(_ d: Data) {
        lock.lock()
        guard state_ == .linked else { lock.unlock(); return }
        packetsOut += 1
        lock.unlock()
        RadioWake.poke()
        channel.write(d)
    }

    private func received(_ d: Data) {
        RadioWake.poke()
        lock.lock()
        var bytes = d
        if state_ == .exchanging {
            exchangeBuf.append(d)
            guard exchangeBuf.count >= BLEWire.exchangeSize else { lock.unlock(); return }
            let msg = Data(exchangeBuf.prefix(BLEWire.exchangeSize))
            bytes = Data(exchangeBuf.dropFirst(BLEWire.exchangeSize))
            exchangeBuf = Data()
            guard let key = BLEWire.parseExchange(msg) else { lock.unlock(); finish("bad pubkey exchange"); return }
            guard key != ourKey else { lock.unlock(); finish("own key"); return }
            peerKey = key
            state_ = .identified
            timer?.cancel()
            timer = nil
            lock.unlock()
            onIdentified?(self, key)
            lock.lock()
        }
        guard state_ == .identified || state_ == .linked else { lock.unlock(); return }
        let packets: [Data]
        do { packets = try deframer.push(bytes) } catch {
            lock.unlock(); finish("stream not framed: \(error)"); return
        }
        packetsIn += packets.count
        if state_ == .identified {
            for p in packets where pending.count < Self.maxPending { pending.append(p) }
            lock.unlock()
            return
        }
        let l = link
        lock.unlock()
        packets.forEach { l?.toEngine($0) }
    }

    private func finish(_ why: String) {
        lock.lock()
        guard state_ != .closed else { lock.unlock(); return }
        state_ = .closed
        let l = link; link = nil
        pending = []
        let t = timer; timer = nil
        lock.unlock()
        t?.cancel()
        l?.close()
        // The channel clears its own callbacks on its stream thread (Tron S1).
        channel.close()
        onClosed?(self, why)
        onClosed = nil
        onIdentified = nil
    }
}
