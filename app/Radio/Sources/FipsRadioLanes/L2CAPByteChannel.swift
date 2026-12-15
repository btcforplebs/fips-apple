import Foundation
import CoreBluetooth

/// One thread with a run loop for every L2CAP channel's streams
/// (CBL2CAPChannel hands out plain Input/OutputStreams that need one).
final class StreamThread: NSObject, @unchecked Sendable {
    static let shared = StreamThread()
    private var thread: Thread!
    private let ready = DispatchSemaphore(value: 0)
    private(set) var runLoop: RunLoop!

    private override init() {
        super.init()
        thread = Thread { [unowned self] in
            self.runLoop = RunLoop.current
            // A port keeps the run loop alive with no streams scheduled.
            RunLoop.current.add(NSMachPort(), forMode: .default)
            self.ready.signal()
            while true { RunLoop.current.run(mode: .default, before: .distantFuture) }
        }
        thread.name = "fipsradio.streams"
        thread.qualityOfService = .userInitiated
        thread.start()
        ready.wait()
    }

    func perform(_ block: @escaping () -> Void) {
        runLoop.perform(inModes: [.default], block: block)
        CFRunLoopWakeUp(runLoop.getCFRunLoop())
    }
}

/// A CBL2CAPChannel as a ByteChannel. All stream work runs on StreamThread.
final class L2CAPByteChannel: NSObject, ByteChannel, StreamDelegate, @unchecked Sendable {
    var onBytes: ((Data) -> Void)?
    var onClosed: (() -> Void)?

    private let channel: CBL2CAPChannel
    /// Keep the peripheral (and its connection) alive with the channel.
    private let keepAlive: AnyObject?
    private var outQueue = Data()
    private var closed = false
    /// Write backlog cap: beyond it, packets are dropped (FIPS retries).
    static let maxBacklog = 64 * 1024

    init(channel: CBL2CAPChannel, keepAlive: AnyObject?) {
        self.channel = channel
        self.keepAlive = keepAlive
    }

    func open() {
        StreamThread.shared.perform { [self] in
            guard let rl = StreamThread.shared.runLoop else { return }
            for s in [channel.inputStream as Stream?, channel.outputStream as Stream?].compactMap({ $0 }) {
                s.delegate = self
                s.schedule(in: rl, forMode: .default)
                s.open()
            }
        }
    }

    func write(_ d: Data) {
        StreamThread.shared.perform { [self] in
            guard !closed else { return }
            guard outQueue.count + d.count <= Self.maxBacklog else { return }
            outQueue.append(d)
            flush()
        }
    }

    func close() {
        StreamThread.shared.perform { [self] in shutdown(notify: false) }
    }

    private func flush() {
        guard let out = channel.outputStream else { return }
        while !outQueue.isEmpty, out.hasSpaceAvailable {
            let n = outQueue.withUnsafeBytes { b in
                out.write(b.bindMemory(to: UInt8.self).baseAddress!, maxLength: outQueue.count)
            }
            if n <= 0 { if n < 0 { shutdown(notify: true) }; return }
            outQueue.removeFirst(n)
        }
    }

    func stream(_ s: Stream, handle e: Stream.Event) {
        switch e {
        case .hasBytesAvailable:
            guard let input = s as? InputStream else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            while input.hasBytesAvailable {
                let n = input.read(&buf, maxLength: buf.count)
                if n <= 0 { if n < 0 { shutdown(notify: true) }; break }
                onBytes?(Data(buf[0..<n]))
            }
        case .hasSpaceAvailable:
            flush()
        case .errorOccurred, .endEncountered:
            shutdown(notify: true)
        default:
            break
        }
    }

    private func shutdown(notify: Bool) {
        guard !closed else { return }
        closed = true
        for s in [channel.inputStream as Stream?, channel.outputStream as Stream?].compactMap({ $0 }) {
            s.delegate = nil
            s.close()
            if let rl = StreamThread.shared.runLoop { s.remove(from: rl, forMode: .default) }
        }
        outQueue = Data()
        let cb = onClosed
        onClosed = nil
        onBytes = nil
        if notify { cb?() }
    }
}
