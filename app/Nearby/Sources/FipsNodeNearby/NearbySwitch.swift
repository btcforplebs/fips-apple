#if canImport(SwiftUI)
import SwiftUI
import Network

/// The app half: reads and sets Nearby in the tunnel over its existing
/// sendProviderMessage path (the `send` closure), so the app owns no radio.
@MainActor
@Observable
public final class NearbyModel {
    public private(set) var reply: NearbyReply
    /// The last choice, kept in the app too so the switch shows it while
    /// the tunnel is off (the tunnel's own copy is what it acts on).
    private let defaults: UserDefaults
    @ObservationIgnored private let send: (Data) async throws -> Data
    @ObservationIgnored private var poll: Task<Void, Never>?

    public init(defaults: UserDefaults = .standard, send: @escaping (Data) async throws -> Data) {
        self.defaults = defaults
        self.send = send
        reply = NearbyReply(enabled: defaults.bool(forKey: NearbyService.enabledKey),
                            lan: NearbyService.lanEnabled(defaults), state: .off, peers: [])
    }

    public var enabled: Bool { reply.enabled }
    public var lan: Bool { reply.lan }

    /// iOS refused this app the local network (Settings > FIPS Node > Local
    /// Network is off), so the LAN lane finds nobody. Read from the app's own
    /// Bonjour browse; the tunnel's browse is refused the same way.
    public private(set) var localNetworkDenied = false

    private func askPermission() {
        NearbyPermission.ask { [weak self] denied in self?.localNetworkDenied = denied }
    }

    /// The LAN lane's switch. Turning it on asks for Local Network in the app
    /// (the tunnel can't show the prompt).
    public func setLAN(_ on: Bool) {
        defaults.set(on, forKey: NearbyService.lanKey)
        reply.lan = on
        if on { askPermission() }
        Task { await ask(NearbyRequest(lan: on)) }
    }

    /// With the LAN on by default, the Local Network prompt has to come from
    /// the app once, or the tunnel's browse is refused without a word. Call at
    /// launch, and again where `localNetworkDenied` is shown (it can change in
    /// Settings while the app is away).
    public func askPermissionIfLANOn() {
        if NearbyService.lanEnabled(defaults) { askPermission() }
    }

    public func setEnabled(_ on: Bool) {
        defaults.set(on, forKey: NearbyService.enabledKey)
        reply.enabled = on
        if on { askPermission() }
        Task { await ask(NearbyRequest(set: on)) }
    }

    /// Reads every 2 s while the switch is on screen.
    public func startPolling() {
        guard poll == nil else { return }
        poll = Task { [weak self] in
            // Tell a tunnel that started before the app's choice reached it.
            if let self {
                await self.ask(NearbyRequest(set: self.defaults.bool(forKey: NearbyService.enabledKey),
                                             lan: NearbyService.lanEnabled(self.defaults)))
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                await self.ask(NearbyRequest(set: self.pendingSet(), lan: self.pendingLAN()))
            }
        }
    }

    public func stopPolling() { poll?.cancel(); poll = nil }

    /// The app's choice again while the tunnel's differs: a set sent while
    /// the tunnel was restarting is lost (device check, 12-08), so it is
    /// resent until the tunnel answers with it.
    func pendingSet() -> Bool? {
        let want = defaults.bool(forKey: NearbyService.enabledKey)
        return lastTunnelEnabled == want ? nil : want
    }
    @ObservationIgnored private var lastTunnelEnabled: Bool?

    /// The same for the LAN switch.
    func pendingLAN() -> Bool? {
        let want = NearbyService.lanEnabled(defaults)
        return lastTunnelLAN == want ? nil : want
    }
    @ObservationIgnored private var lastTunnelLAN: Bool?

    func pollOnceForTest() async { await ask(NearbyRequest(set: pendingSet(), lan: pendingLAN())) }

    private func ask(_ req: NearbyRequest) async {
        guard let data = try? await send(req.encoded()),
              let r = try? JSONDecoder().decode(NearbyReply.self, from: data) else {
            // Tunnel off: keep the app's choice, nothing is looking.
            reply = NearbyReply(enabled: defaults.bool(forKey: NearbyService.enabledKey),
                                lan: NearbyService.lanEnabled(defaults), state: .waitingForNode, peers: [])
            lastTunnelEnabled = nil
            lastTunnelLAN = nil
            return
        }
        lastTunnelEnabled = r.enabled
        lastTunnelLAN = r.lan
        reply = r
    }
}

/// "Find phones nearby", off by default, for the home screen.
public struct NearbySwitch: View {
    @Bindable var model: NearbyModel
    public init(model: NearbyModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) })) {
                Label("Find phones nearby", systemImage: "antenna.radiowaves.left.and.right")
            }
            Text(NearbyReply.caption)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let s = model.reply.statusLine {
                Text(s)
                    .font(.footnote.weight(.medium))
                    .contentTransition(.opacity)
                    .animation(.default, value: s)
            }
        }
        .onAppear { model.startPolling() }
        .onDisappear { model.stopPolling() }
    }
}

/// The LAN lane's switch, for Advanced (fips-android's "LAN" lane): on by
/// default, finds FIPS devices on the same Wi-Fi or hotspot by Bonjour.
public struct NearbyLANSwitch: View {
    @Bindable var model: NearbyModel
    public init(model: NearbyModel) { self.model = model }

    public var body: some View {
        Section {
            Toggle(isOn: Binding(get: { model.lan }, set: { model.setLAN($0) })) {
                Label("LAN", systemImage: "wifi")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Links this node to FIPS devices on the same Wi-Fi or hotspot, found by Bonjour (`_fips._udp`): Android phones running FIPS, Myco or fips2go, Macs, and iPhones with this on. " + NearbyReply.caption)
                if let s = model.reply.statusLine {
                    Text(s).fontWeight(.medium)
                        .contentTransition(.opacity)
                        .animation(.default, value: s)
                }
            }
        }
        .onAppear { model.startPolling() }
        .onDisappear { model.stopPolling() }
    }
}

/// iOS asks for Local Network once per app, and the prompt can't come from
/// the tunnel extension. A short browse from the app, when the switch turns
/// on, asks in the app so the tunnel's radio is allowed too (both are the
/// same app for the privacy check). Needs NSBonjourServices `_fips._udp`
/// and NSLocalNetworkUsageDescription in the APP's Info.plist.
@MainActor
enum NearbyPermission {
    private static var browser: NWBrowser?
    private static var onDenied: ((Bool) -> Void)?

    /// `denied` hears true when iOS refuses the browse for privacy, false
    /// once it runs; a browse cut short by the 5 s cancel says nothing.
    static func ask(_ denied: ((Bool) -> Void)? = nil) {
        if let denied { onDenied = denied }
        guard browser == nil else { return }
        let p = NWParameters.udp
        p.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: NearbyAdvert.serviceType, domain: NearbyAdvert.domain), using: p)
        b.stateUpdateHandler = { state in
            guard let d = Self.denied(state) else { return }
            MainActor.assumeIsolated { onDenied?(d) }
        }
        b.start(queue: .main)
        browser = b
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            browser?.cancel()
            browser = nil
        }
    }

    /// kDNSServiceErr_PolicyDenied: the Local Network privacy refusal.
    static let policyDenied: Int32 = -65570

    /// What a browse state says about Local Network: true = denied,
    /// false = allowed (it runs), nil = nothing yet.
    nonisolated static func denied(_ state: NWBrowser.State) -> Bool? {
        switch state {
        case .ready: return false
        case .waiting(let e), .failed(let e):
            if case .dns(let code) = e, code == policyDenied { return true }
            return nil
        default: return nil
        }
    }
}
#endif
