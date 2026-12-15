import Foundation

/// A hook the app uses to stay awake while radio traffic is moving.
///
/// iOS suspends a backgrounded app a few seconds after it last ran, Bluetooth
/// background modes or not; a Bluetooth event wakes it again only briefly.
/// Each packet in either direction and each CoreBluetooth callback calls
/// `poke()`, and the app answers by holding a background task for a few
/// seconds, so a heartbeat that woke us can be relayed to the node and the
/// node's answer relayed back before we're suspended again. The package
/// can't import UIKit (it also builds for macOS), hence the hook.
public enum RadioWake {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hook: (@Sendable () -> Void)?

    public static func set(_ f: (@Sendable () -> Void)?) { lock.lock(); hook = f; lock.unlock() }

    static func poke() {
        lock.lock(); let f = hook; lock.unlock()
        f?()
    }
}
