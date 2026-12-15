import SwiftUI
import FipsNodeStatus
import FipsNodeSettings
import FipsNodeNearby

/// Ways to connect, after fips-android's LanesScreen: pushed from Home, one
/// panel with a row per lane (glyph, what it is doing, its switch), what is
/// still blocking a lane under it, then the internet ways. The Mac shows
/// the same page with no Bluetooth row, and its fixed port under LAN.
struct WaysToConnectView: View {
    @Bindable var nearby: NearbyModel
    #if os(iOS)
    @Bindable var bluetooth: BluetoothModel
    #endif
    @State var model: WaysModel
    let yaml: String
    /// Under the LAN row: where this node listens (the Mac). Nil on iOS.
    var lanNote: String? = nil

    private var configured: [Way: Int] {
        Ways.configured(yaml, droplet: PublicNodes.middle?.npub,
                        publicNpubs: Set(PublicBootstrap.recommended.map(\.npub)))
    }

    var body: some View {
        Page("Ways to connect") {
            Panel {
                row(.lan, on: nearby.lan, toggle: Binding(get: { nearby.lan }, set: { nearby.setLAN($0) }))
                if let b = blocker(.lan) { LaneBlockerCard(blocker: b) }
                if let lanNote {
                    Text(lanNote).font(.caption).foregroundStyle(FipsNodeTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.leading, 42)
                }
                #if os(iOS)
                Divider().overlay(FipsNodeTheme.border)
                row(.bluetooth, on: bluetooth.on, toggle: $bluetooth.on)
                if let b = blocker(.bluetooth) { LaneBlockerCard(blocker: b) }
                NavigationLink {
                    BluetoothView(model: bluetooth, inStack: true)
                } label: {
                    HStack {
                        Text("Bluetooth details").font(.footnote)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(FipsNodeTheme.cyan)
                    .padding(.leading, 42)
                }
                #endif
            }
            Panel("Internet") {
                ForEach(Array(Ways.internet(configured: configured).enumerated()), id: \.element) { i, way in
                    if i > 0 { Divider().overlay(FipsNodeTheme.border) }
                    row(way, on: true, toggle: nil)
                }
            }
            Panel {
                Quiet(WaysWords.footer)
            }
        }
        .onAppear { model.start(); nearby.startPolling(); nearby.askPermissionIfLANOn() }
        .onDisappear { model.stop(); nearby.stopPolling() }
    }

    /// What is stopping a nearby lane whose switch is on (LaneBlocker.swift).
    private func blocker(_ way: Way) -> LaneBlocker? {
        #if DEBUG
        if let d = LaneBlocker.demo.first(where: { $0.way == way }) { return d }
        #endif
        switch way {
        case .lan: return LaneBlocker.lan(on: nearby.lan, localNetworkDenied: nearby.localNetworkDenied)
        #if os(iOS)
        case .bluetooth: return LaneBlocker.bluetooth(on: bluetooth.on, state: bluetooth.status.bluetooth)
        #endif
        default: return nil
        }
    }

    private func row(_ way: Way, on: Bool, toggle: Binding<Bool>?) -> some View {
        let s = model.stats[way]
        let linked = model.running && on && (s?.linked ?? 0) > 0
        let blocked = blocker(way) != nil
        return HStack(spacing: 14) {
            Image(systemName: way.glyph)
                .font(.title3)
                .frame(width: 28)
                .foregroundStyle(blocked ? FipsNodeTheme.amber : linked ? FipsNodeTheme.cyanBright
                                 : on ? FipsNodeTheme.cyan : FipsNodeTheme.textSecondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(way.title).foregroundStyle(FipsNodeTheme.textPrimary)
                Text(Ways.line(way, on: on, nodeRunning: model.running, stats: s, configured: (way == .lan || way == .bluetooth) ? nil : configured[way] ?? 0))
                    .font(.footnote)
                    .foregroundStyle(FipsNodeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 0)
            if let toggle {
                Toggle(way.title, isOn: toggle).labelsHidden().tint(FipsNodeTheme.cyan)
                    #if os(macOS)
                    .toggleStyle(.switch)
                    #endif
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// The page's footer, by device. Pure, so it is tested.
enum WaysWords {
    #if os(macOS)
    static let footer = "The internet ways (public nodes and peers you added) are always on while the node is; change them on Peers. The LAN switch starts and stops finding nodes on this network only; the node keeps running. " + NearbyReply.caption + " Nothing here posts where this Mac is, and it never asks the router to open a port."
    #else
    static let footer = "The internet ways (public nodes and peers you added) are always on while the node is; change them on Peers. A switch above starts and stops that radio only; the node keeps running. " + NearbyReply.caption + " Nothing here posts where this phone is."
    #endif
}
