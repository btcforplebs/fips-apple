import SwiftUI
import AppKit

/// The trust sheet's own panel, as the iPhone's TrustWindow: it shows over
/// everything whether or not the main window is open, so a link never waits
/// on a hidden window (Tron M1). Closing it is Don't Allow.
@MainActor
enum TrustPanel {
    private static var panel: NSPanel?
    private static var closer: Closer?

    static func show<V: View>(_ view: V, onClose: @escaping () -> Void) {
        let p = panel ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 520),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        p.title = "FIPS Node (beta)"
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.contentView = NSHostingView(rootView: view.frame(width: 440, height: 520))
        let c = Closer(onClose: onClose)
        p.delegate = c
        closer = c
        panel = p
        p.center()
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        MacAppModel.log.notice("trust panel shown, visible=\(p.isVisible, privacy: .public)")
    }

    static func hide() {
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        closer = nil
    }

    /// The panel's close button: the prompt goes, as with Don't Allow.
    private final class Closer: NSObject, NSWindowDelegate {
        let onClose: () -> Void
        init(onClose: @escaping () -> Void) { self.onClose = onClose }
        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated { onClose() }
        }
    }
}
