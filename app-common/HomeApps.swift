import SwiftUI
import FipsNodeStatus
import FipsNodeSettings
import FipsNodeNearby

// Home's last parts, shared by the iPhone (NodeHome) and the Mac (app-mac
// MacHome): the apps that use this node.

/// "Apps using this node": the tunnel's list for this run, merged into the
/// saved book. On the Mac the list holds the apps that asked `status` or
/// `resolve` (its bridge answers nothing else).
@MainActor
@Observable
final class BridgeAppsModel {
    private(set) var apps = BridgeAppBook.merge(BridgeAppBook.load(), [])

    func read(_ source: (any StatusSource)?) async {
        guard let source, let raw = try? await source.control(BridgeAppBook.command),
              let seen = BridgeAppBook.parse(raw) else { return }
        let merged = BridgeAppBook.merge(apps, seen)
        if merged != apps { apps = merged; BridgeAppBook.save(merged) }
    }
}

/// "Apps using this node", after fips-android's Apps screen: each app that
/// has talked to the bridge port (127.0.0.1:4240), by the name it gave, with
/// when it was first and last seen.
struct AppsPanel: View {
    let apps: [BridgeApp]

    var body: some View {
        Panel("Apps using this node") {
            if apps.isEmpty {
                Quiet("No apps yet")
            } else {
                ForEach(Array(apps.enumerated()), id: \.element.name) { i, a in
                    if i > 0 { Divider().overlay(FipsNodeTheme.border) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(a.name.isEmpty ? "Unnamed app" : a.name)
                            .font(.subheadline).foregroundStyle(FipsNodeTheme.textPrimary).lineLimit(1)
                        Text("First seen \(Self.when(a.firstSeen)) · last seen \(Self.when(a.lastSeen))")
                            .font(.caption).foregroundStyle(FipsNodeTheme.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                Quiet("Each app names itself; FIPS Node can't check the name.")
            }
        }
        .accessibilityIdentifier("appsPanel")
    }

    static func when(_ t: Double, now: Date = Date()) -> String {
        let d = Date(timeIntervalSince1970: t)
        if now.timeIntervalSince(d) < 60 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: d, relativeTo: now)
    }
}
