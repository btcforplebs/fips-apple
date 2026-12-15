import SwiftUI
import AppKit

/// Dev screenshots without Screen Recording: `-snapshot <dir>` draws each page
/// of Home (home, peers, ways, apps, setup: NodeHome's names) of the app's
/// own window into <dir>/<page>.png from inside the process, then leaves the
/// app running.
@MainActor
enum Snapshot {
    static func runIfAsked(app: MacAppModel) async {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-snapshot"), i + 1 < args.count else { return }
        // Sandboxed: a relative name lands in the app container's tmp.
        let dir = args[i + 1].hasPrefix("/") ? URL(fileURLWithPath: args[i + 1]) : FileManager.default.temporaryDirectory.appendingPathComponent(args[i + 1])
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tabs = (args.firstIndex(of: "-tabs").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "home,peers,ways")
            .split(separator: ",").map(String.init)
        for t in tabs {
            if t == "menubar" { await menuBar(app: app, into: dir); continue }
            NotificationCenter.default.post(name: .fipsNodeOpenPage, object: t)
            try? await Task.sleep(for: .seconds(4))
            guard let view = NSApp.windows.first(where: { $0.isVisible })?.contentView else { continue }
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(t).png"))
        }
    }

    /// `-tabs menubar`: menubar-icon.png is our real status item, drawn from
    /// its own window (the dot: blue on, grey off).
    /// menubar.png is the menu bar panel: the same MenuBarPanel view, hosted
    /// in a window of its own, because a status item can't be clicked from
    /// inside the app without real mouse input.
    private static func menuBar(app: MacAppModel, into dir: URL) async {
        try? await Task.sleep(for: .seconds(4))
        func buttons(_ v: NSView) -> [NSButton] { (v as? NSButton).map { [$0] } ?? v.subviews.flatMap(buttons) }
        let statusWindows = NSApp.windows.filter { String(describing: type(of: $0)).contains("StatusBar") }
        if let button = statusWindows.compactMap(\.contentView).flatMap(buttons).first {
            draw(button, to: dir.appendingPathComponent("menubar-icon.png"))
        } else {
            log("menubar: no status item")
        }
        let host = NSHostingView(rootView: MenuBarPanel(app: app))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let w = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = host
        w.setFrameOrigin(NSPoint(x: 40, y: 40))
        w.orderFront(nil)
        try? await Task.sleep(for: .seconds(1))
        draw(host, to: dir.appendingPathComponent("menubar.png"))
        w.orderOut(nil)
        log("menubar: drew panel \(Int(host.bounds.width))x\(Int(host.bounds.height)), status items \(statusWindows.count)")
    }

    private static func draw(_ view: NSView, to url: URL) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func log(_ s: String) { MacAppModel.log.notice("snapshot \(s, privacy: .public)") }
}
