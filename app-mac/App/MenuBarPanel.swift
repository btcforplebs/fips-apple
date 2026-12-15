import SwiftUI
import AppKit
import FipsNodeSettings

/// The menu bar panel: the switch, the peer count, the window, Quit.
struct MenuBarPanel: View {
    @Bindable var app: MacAppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Circle().fill(app.running ? FipsNodeTheme.cyan : FipsNodeTheme.textMuted).frame(width: 10, height: 10)
                Text("FIPS Node").font(.headline).foregroundStyle(FipsNodeTheme.textPrimary)
                Spacer()
                Toggle("FIPS", isOn: Binding(get: { app.running }, set: { on in app.setRunning(on) }))
                    .toggleStyle(.switch).labelsHidden().tint(FipsNodeTheme.green)
                    .disabled(app.switching)
                    .accessibilityLabel("FIPS on")
            }
            .padding(.bottom, 8)
            HStack(spacing: 6) {
                Circle().fill(app.running ? FipsNodeTheme.green : FipsNodeTheme.textMuted).frame(width: 7, height: 7)
                Text(app.running ? MenuBarText.peers(app.peerCount) : "Off")
                    .font(.subheadline).foregroundStyle(FipsNodeTheme.textSecondary)
            }
            .padding(.bottom, 10)
            if let problem = app.switchProblem {
                Text(problem).font(.caption).foregroundStyle(FipsNodeTheme.amber).padding(.bottom, 8)
            }
            Divider().overlay(FipsNodeTheme.border)
            row("Open window", systemImage: "macwindow") { app.show(openWindow) }
            Divider().overlay(FipsNodeTheme.border)
            row("Quit", systemImage: "power") { app.quit() }
        }
        .padding(14)
        .frame(width: 270)
        .background(FipsNodeTheme.panel)
        .preferredColorScheme(FipsNodeTheme.colorScheme)
    }

    private func row(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button {
            dismiss()
            action()
        } label: {
            Label(title, systemImage: systemImage)
                .foregroundStyle(FipsNodeTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .labelStyle(PanelRowLabel())
    }
}

private struct PanelRowLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 10) {
            configuration.icon.foregroundStyle(FipsNodeTheme.cyan).frame(width: 18)
            configuration.title
        }
    }
}

/// Keeps the app alive in the menu bar after its window closes: the Dock
/// icon goes away, and comes back with the window. The dot is always in the
/// menu bar, on or off, so closing the window never quits.
@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            guard let w = note.object as? NSWindow, (w.identifier?.rawValue ?? "").hasPrefix(MacAppModel.mainWindowID) else { return }
            MainActor.assumeIsolated { NSApp.setActivationPolicy(.accessory) }
        }
    }

    /// `fipsnode://trust?npub=…&name=…&from=…` (app-common TrustLink.swift):
    /// here rather than `.onOpenURL`, so a link is taken with the window
    /// closed (menu bar only) or when it launches the app. The sheet has its
    /// own panel (TrustPanel); nothing is added without Allow.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { MacAppModel.shared.open(url) }
    }

    /// The menu bar dot stays, so the app does too.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
