import AppKit

/// The menu bar icon: a small filled dot, light blue (FipsNodeTheme.cyan,
/// #5ab7e0) while the node is on, the system's secondary grey while it is
/// off (Logen 6c7c9552). Not a template image, so the blue shows.
enum FipsMark {
    /// FipsNodeTheme.cyan as an NSColor (#5ab7e0).
    static let onColor = NSColor(srgbRed: 0x5A / 255.0, green: 0xB7 / 255.0, blue: 0xE0 / 255.0, alpha: 1)

    /// An image `points` square with a dot `dot` points across in its middle.
    static func image(on: Bool, points: CGFloat = 18, dot: CGFloat = 9) -> NSImage {
        let img = NSImage(size: NSSize(width: points, height: points), flipped: false) { rect in
            // Drawn at draw time, so the grey follows the menu bar's appearance.
            (on ? onColor : NSColor.secondaryLabelColor).setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.midX - dot / 2, y: rect.midY - dot / 2, width: dot, height: dot)).fill()
            return true
        }
        img.isTemplate = false
        img.accessibilityDescription = on ? "FIPS Node: on" : "FIPS Node: off"
        return img
    }
}
