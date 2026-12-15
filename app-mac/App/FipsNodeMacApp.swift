import SwiftUI
import AppKit
import os
import FipsNode
import FipsNodeStatus
import FipsNodeSettings
import FipsNodeKeys
import FipsNodeNearby

@main
struct FipsNodeMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var delegate
    @State private var app = MacAppModel.shared
    var body: some Scene {
        // One window: closing it leaves the app in the menu bar
        // (MacAppDelegate); the menu bar panel opens it again.
        Window("FIPS Node (beta)", id: MacAppModel.mainWindowID) {
            MacRootView(app: app)
                .frame(minWidth: 520, minHeight: 640)
                .preferredColorScheme(FipsNodeTheme.colorScheme)
                .tint(FipsNodeTheme.cyan)
                .task { await Snapshot.runIfAsked(app: app) }
        }
        .defaultSize(width: 620, height: 820)
        .commands {
            CommandGroup(after: .appSettings) { NodeKeyImportCommand() }
        }
        // Use an existing node key (app menu): node keys only.
        Window(NodeKeyImportWords.title, id: MacAppModel.nodeKeyWindowID) {
            NodeKeyImportWindow(app: app)
                .frame(minWidth: 480, minHeight: 360)
                .preferredColorScheme(FipsNodeTheme.colorScheme)
                .tint(FipsNodeTheme.cyan)
        }
        .defaultSize(width: 520, height: 420)
        // The menu bar icon: a light blue dot while the node is on, grey off.
        MenuBarExtra {
            MenuBarPanel(app: app)
        } label: {
            Image(nsImage: FipsMark.image(on: app.running))
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
@Observable
final class MacAppModel {
    /// The one model: MacAppDelegate hands it `fipsnode://` links.
    static let shared = MacAppModel()
    /// What Settings edits. Only a config that keeps MacConfigRules is saved
    /// and handed to the tunnel; otherwise `configProblem` says why.
    var yaml: String {
        didSet {
            guard yaml != oldValue else { return }
            if let store, yaml != store.yaml { try? store.replace(yaml: yaml) }
            configProblem = MacConfigRules.problem(yaml)
            guard configProblem == nil else { return }
            MacNodeConfig.save(yaml)
            savedYAML = yaml
            pushConfig()
        }
    }
    private(set) var savedYAML: String
    var configProblem: String?
    var keyProblem: String?
    /// The mesh key's npub (its own key, never an account key).
    private(set) var npub: String?
    var running = false
    /// Direct peers from show_peers while on; nil until it first answers.
    private(set) var peerCount: Int?
    /// A switch from the menu bar is in progress.
    private(set) var switching = false
    var switchProblem: String?
    static let mainWindowID = "main"
    static let nodeKeyWindowID = "nodeKey"

    /// The config as Peers edits it. Every edit comes back through `yaml`,
    /// so it is checked against MacConfigRules and saved there.
    @ObservationIgnored private(set) var store: ConfigStore!
    /// The running node as Home and Peers show it (polled while on screen).
    @ObservationIgnored private(set) var node: NodeModel!

    let keyStore = NodeKeyStore(accessGroup: FipsNodeShared.keyAccessGroup)
    static let log = Logger(subsystem: "com.havenapp.fipsnode.mac", category: "app")
    @ObservationIgnored private(set) var source: TunnelSource!
    /// The LAN switch (Bonjour advert + browse in the tunnel), as on the iPhone.
    @ObservationIgnored private(set) var nearby: NearbyModel!
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var askedLocalNetwork = false

    init() {
        AdvancedMode.migrate() // "Help route for others" (as on the iPhone); its switch went with Advanced
        let d = UserDefaults.standard
        // The Mac's own pages (Link your iPhone, Advanced) went: Home is the iPhone's.
        for old in ["fipsNodeMac.tab", "fipsNodeMac.page", "fipsNodeMac.advancedTab"] { d.removeObject(forKey: old) }
        // A Mac that already ran FIPS has said yes to the VPN prompt: no card.
        if d.object(forKey: SetupStep.doneKey) == nil, d.object(forKey: MacNodeConfig.defaultsKey) != nil {
            d.set(true, forKey: SetupStep.doneKey)
        }
        // The key first: the starter's public-node picks hang off its npub.
        let startKey = try? NodeKeyStore(accessGroup: FipsNodeShared.keyAccessGroup).loadOrGenerate()
        let start = MacNodeConfig.loadOrCreate(npub: startKey.flatMap(Self.npub(for:)))
        yaml = start
        savedYAML = start
        configProblem = MacConfigRules.problem(start)
        source = TunnelSource(yaml: { [weak self] in self?.savedYAML ?? start })
        // The profile may hold an older YAML than the one saved: hand it over.
        if configProblem == nil { Task { [source] in await source?.configChanged() } }
        nearby = NearbyModel(send: { [source] msg in
            guard let source else { throw TunnelSourceError.notConnected }
            return try await source.sendRaw(msg)
        })
        // A Mac that already ran FIPS asks for Local Network now; a new one
        // when the VPN setup card is done (as on the iPhone).
        if UserDefaults.standard.bool(forKey: SetupStep.doneKey) { nearby.askPermissionIfLANOn() }
        let store = ConfigStore(yaml: start)
        self.store = store
        store.onChange = { [weak self] in self?.yaml = $0 }
        node = NodeModel(source: { [weak self] in self?.waysSource }, engine: { [weak self] in self?.source })
        ensureKey()
        Task { await self.pollRunning() }
        // Dev: `-autostart YES` turns FIPS on at launch, like the switch.
        if UserDefaults.standard.bool(forKey: "autostart") {
            Task {
                do { try await self.source.setRunning(true) }
                catch { Self.log.error("autostart: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    var port: Int? { MacConfigRules.udpPort(savedYAML) }
    /// Where Home, Peers and Ways to connect read the node: the tunnel (a
    /// demo source under `-waysDemo YES` in Debug, for stills, as on the iPhone).
    /// The ring still switches the real tunnel (NodeModel's engine): take
    /// stills from a build with a throwaway bundle id.
    var waysSource: StatusSource {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "waysDemo") { return WaysDemoSource() }
        #endif
        return source
    }
    /// Under Ways to connect's LAN row: where devices on this network dial it.
    var lanNote: String? { MacWays.lanNote(port: port, hosts: LANAddresses.current()) }

    /// No set-up: the node key is made silently on first run.
    func ensureKey() {
        do {
            let k = try keyStore.loadOrGenerate()
            npub = Self.npub(for: k)
            keyProblem = nil
        } catch { keyProblem = error.localizedDescription }
    }

    /// After "Use an existing node key" saved a key: show its npub, and
    /// restart the tunnel on it if FIPS is on (the tunnel reads the key at
    /// start). Never turns FIPS on.
    func nodeKeyChanged() {
        ensureKey()
        switchProblem = nil
        Task { [source] in
            do {
                try await source?.restartIfRunning()
            } catch {
                switchProblem = KeyRestart.problem(error)
            }
        }
    }

    private func pollRunning() async {
        while true {
            if let d = try? await source.nodeStatusJSON(),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                let was = running
                running = o["running"] as? Bool ?? false
                // The first run on this Mac: the Local Network prompt for the
                // LAN lane comes from the app, never the tunnel.
                if running, !was, !askedLocalNetwork { askedLocalNetwork = true; nearby.askPermissionIfLANOn() }
            }
            if running, let d = try? await source.control("show_peers"), let n = MenuBarText.peerCount(d) {
                peerCount = n
            } else if !running {
                peerCount = nil
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// The menu bar switch: same path as the window's switch.
    func setRunning(_ on: Bool) {
        guard !switching else { return }
        switching = true
        switchProblem = nil
        Task {
            do {
                try await source.setRunning(on)
                running = on
                if !on { peerCount = nil }
            } catch { switchProblem = error.localizedDescription }
            switching = false
        }
    }

    /// Bring the window back and the app to the front.
    func show(_ openWindow: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: Self.mainWindowID)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Quit turns the node off first, so FIPS is never left running with no
    /// menu bar icon to show it.
    func quit() {
        Task {
            if running { try? await source.setRunning(false) }
            NSApp.terminate(nil)
        }
    }

    private func pushConfig() {
        pushTask?.cancel()
        pushTask = Task { [source] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await source?.configChanged()
        }
    }

    // MARK: fipsnode://trust (app-common TrustLink.swift), as on the iPhone

    /// The trust sheet on screen, if any, in its own panel (TrustPanel):
    /// it shows with the window closed or the app just launched by the link.
    var trustPrompt: TrustPrompt? {
        didSet {
            guard trustPrompt != oldValue else { return }
            if let prompt = trustPrompt {
                TrustPanel.show(TrustSheet(prompt: prompt, onAllow: { [weak self] in self?.allow($0) },
                                           onClose: { [weak self] in self?.trustPrompt = nil })
                    .preferredColorScheme(FipsNodeTheme.colorScheme),
                    onClose: { [weak self] in self?.trustPrompt = nil })
            } else {
                TrustPanel.hide()
            }
        }
    }

    /// A `fipsnode://` link arrived. While a sheet is up, a second link is
    /// ignored: it could otherwise swap the device under the user's click.
    func open(_ url: URL) {
        guard trustPrompt == nil else { return }
        do {
            let req = try TrustRequest.parse(url)
            switch req.plan(yaml: savedYAML, ownNpub: npub) {
            case .add: trustPrompt = .ask(req)
            case .alreadyTrusted: trustPrompt = .already(req)
            case let .refused(why): trustPrompt = .refused(why)
            }
        } catch {
            trustPrompt = .refused(error as? TrustRequest.Refusal ?? .notATrustLink)
        }
    }

    /// Allow: planned again on the config running now, which may have
    /// changed while the sheet was up. Saving hands it to the tunnel.
    func allow(_ req: TrustRequest) {
        // A config the rules refused would be replaced: say so first.
        guard yaml == savedYAML else {
            trustPrompt = .refused(.rules("a peer change was not saved. Remove it on Peers, then open the link again."))
            return
        }
        switch req.plan(yaml: savedYAML, ownNpub: npub) {
        case let .add(next):
            yaml = next
            trustPrompt = configProblem == nil && savedYAML == next ? nil : .refused(.rules(configProblem ?? "not saved"))
        case .alreadyTrusted: trustPrompt = nil
        case let .refused(why): trustPrompt = .refused(why)
        }
    }

    static func npub(for key: NodeKey) -> String? {
        key.withEngineNsec { nsec in
            guard let p = FipsNodeNpub(nsec) else { return nil }
            defer { FipsNodeFreeString(p) }
            return String(cString: p)
        }
    }
}

/// The window: the iPhone's Home (app-common NodeHome), Mac-sized, with
/// Peers and Ways to connect pushed from it. No Link your iPhone and no
/// Advanced: the iPhone has neither (Logen, FIPS-DNS 45638b32).
struct MacRootView: View {
    @Bindable var app: MacAppModel

    var body: some View {
        // fipsnode://trust links arrive in MacAppDelegate, not here: with
        // the window closed there would be no view to take them (Tron M1).
        NodeHome(app: app, node: app.node, store: app.store)
    }
}

extension MacAppModel: NodeHomeHost {}

extension TunnelSource: FipsNodeEngine {}

/// The app menu's "Use an Existing Node Key…": opens its window.
struct NodeKeyImportCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(NodeKeyImportWords.menuItem) {
            NSApp.setActivationPolicy(.regular)
            openWindow(id: MacAppModel.nodeKeyWindowID)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

/// The window's page, on the app's own key store. A saved key restarts the
/// tunnel if it is on (MacAppModel.nodeKeyChanged).
struct NodeKeyImportWindow: View {
    @StateObject private var model: NodeKeyModel
    let app: MacAppModel

    init(app: MacAppModel) {
        self.app = app
        _model = StateObject(wrappedValue: NodeKeyModel(
            store: app.keyStore, npubFor: MacAppModel.npub(for:),
            onChange: { [weak app] in app?.nodeKeyChanged() }))
    }

    var body: some View {
        NodeKeyImportView(model: model, npubFor: MacAppModel.npub(for:), restartProblem: app.switchProblem)
            .onAppear { model.reload() }
    }
}
