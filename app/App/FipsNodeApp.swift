import SwiftUI
import FipsNode
import FipsNodeStatus
import FipsNodeSettings
import FipsNodeKeys
import FipsNodeNearby

@main
struct FipsNodeApp: App {
    @State private var app = AppModel()
    var body: some Scene {
        WindowGroup {
            RootView(app: app)
                .preferredColorScheme(FipsNodeTheme.colorScheme)
                .tint(FipsNodeTheme.cyan)
        }
    }
}

@MainActor
@Observable
final class AppModel {
    /// What Settings edits. Only a config that keeps ConfigRules is saved
    /// and handed to the tunnel; otherwise `configProblem` says why.
    var yaml: String {
        didSet {
            guard yaml != oldValue else { return }
            if yaml != store.yaml { try? store.replace(yaml: yaml) }
            check()
        }
    }

    /// The config as Home and Peers edit it (phone rules on).
    /// Every edit comes back through `yaml`, so it is checked and saved there.
    @ObservationIgnored private(set) var store: ConfigStore!
    /// The running node, as Home and Peers show it.
    @ObservationIgnored private(set) var node: NodeModel!

    /// Save + hand to the tunnel only a config that keeps ConfigRules.
    private func check() {
        configProblem = ConfigRules.problem(yaml)
        guard configProblem == nil, yaml != savedYAML else { return }
        NodeConfig.save(yaml)
        savedYAML = yaml
        pushConfig()
    }
    /// The last config that kept the rules: what the node runs.
    private(set) var savedYAML: String
    var configProblem: String?
    /// Set when the first key couldn't be made (Keychain locked); retried on
    /// the next foreground.
    var keyProblem: String?

    let keyStore = NodeKeyStore(accessGroup: FipsNodeShared.keyAccessGroup)
    /// Bluetooth lane (app/Radio), off until its switch (Ways to connect).
    let bluetooth = BluetoothModel()
    /// LAN lane (app/Nearby, runs in the tunnel): on by default, like
    /// fips-android. Its switch is on Ways to connect.
    @ObservationIgnored private(set) var nearby: NearbyModel!
    /// Where Home, Peers and Ways to connect read the node: the tunnel (a
    /// demo source under `-waysDemo YES` in Debug, for simulator stills).
    var waysSource: StatusSource {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "waysDemo") { return WaysDemoSource() }
        #endif
        return source
    }
    @ObservationIgnored private(set) var source: TunnelSource!
    @ObservationIgnored private var pushTask: Task<Void, Never>?

    init() {
        AdvancedMode.migrate() // "Help route for others" (ConfigRules); its switch went with Advanced
        // The npub picks this phone's public nodes (PublicBootstrap); the key
        // is made here if new, as ensureKey would a line later.
        let firstNpub = (try? NodeKeyStore(accessGroup: FipsNodeShared.keyAccessGroup).loadOrGenerate())
            .flatMap(AppModel.npub(for:))
        // An install from before the setup cards already has a config (and
        // its VPN and Local Network answers): no cards on its first tap (Tron L2).
        let d = UserDefaults.standard
        if d.object(forKey: SetupStep.doneKey) == nil, d.object(forKey: NodeConfig.defaultsKey) != nil {
            d.set(true, forKey: SetupStep.doneKey)
        }
        let start = NodeConfig.loadOrCreate(npub: firstNpub)
        yaml = start
        savedYAML = start
        configProblem = ConfigRules.problem(start)
        source = TunnelSource(yaml: { [weak self] in self?.savedYAML ?? NodeConfig.starterBase })
        // A starter upgrade above (v4 to v5) changed the YAML under a tunnel
        // that may already be running from the old profile: hand it over now.
        if configProblem == nil { Task { [source] in await source?.configChanged() } }
        nearby = NearbyModel(send: { [source] msg in
            guard let source else { throw TunnelSourceError.notConnected }
            return try await source.sendRaw(msg)
        })
        // Before the first start, the Local Network ask waits for its setup card.
        if UserDefaults.standard.bool(forKey: SetupStep.doneKey) { nearby.askPermissionIfLANOn() }
        let store = ConfigStore(yaml: start)
        store.phonePrivacy = true
        self.store = store
        node = NodeModel(source: { [weak self] in self?.waysSource }, engine: { [weak self] in self?.source })
        ensureKey()
        store.onChange = { [weak self] in self?.yaml = $0 }
        // The iris seeds follow the Public Seeds switch (FipsNodeHome did this on appear).
        store.ensurePublicNodes()
        // "Help route for others" writes its flag and the YAML; whichever
        // lands second, check again so the pair is judged together.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { if self?.configProblem != nil { self?.check() } }
        }
    }
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var hooksRan = false
    /// Dev launch arguments (DevHooks.swift); once per launch.
    func runDevHooks() {
        guard !hooksRan else { return }
        hooksRan = true
        #if DEBUG
        DevHooks.run(app: self)
        #endif
    }

    /// No set-up: the node key is made silently on first run.
    func ensureKey() {
        do { _ = try keyStore.loadOrGenerate(); keyProblem = nil }
        catch { keyProblem = error.localizedDescription }
    }

    /// Debounced: form edits arrive per keystroke.
    private func pushConfig() {
        pushTask?.cancel()
        pushTask = Task { [source] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await source?.configChanged()
        }
    }

    // MARK: fipsnode://trust (TrustLink.swift)

    /// The trust sheet on screen, if any.
    var trustPrompt: TrustPrompt?

    /// A `fipsnode://` link arrived. While a sheet is up, a second link is
    /// ignored: it could otherwise swap the device under the user's finger.
    func open(_ url: URL) {
        guard trustPrompt == nil else { return }
        do {
            let req = try TrustRequest.parse(url)
            switch req.plan(yaml: savedYAML, ownNpub: ownNpub()) {
            case .add: trustPrompt = .ask(req)
            case .alreadyTrusted: trustPrompt = .already(req)
            case let .refused(why): trustPrompt = .refused(why)
            }
        } catch {
            trustPrompt = .refused(error as? TrustRequest.Refusal ?? .notATrustLink)
        }
    }

    /// The user tapped Allow. Planned again on the config running now, which
    /// may have changed while the sheet was up. Saving hands the config to
    /// the tunnel, which restarts on it with the device in `inbound_from:`.
    func allow(_ req: TrustRequest) {
        // An unsaved (invalid) Settings edit would be replaced: ask first (Tron #3).
        guard yaml == savedYAML else {
            trustPrompt = .refused(.rules("finish or undo your Settings edit first, then open the link again."))
            return
        }
        switch req.plan(yaml: savedYAML, ownNpub: ownNpub()) {
        case let .add(next):
            yaml = next
            trustPrompt = configProblem == nil && savedYAML == next ? nil : .refused(.rules(configProblem ?? "not saved"))
        case .alreadyTrusted: trustPrompt = nil
        case let .refused(why): trustPrompt = .refused(why)
        }
    }

    private func ownNpub() -> String? {
        (try? keyStore.loadOrGenerate()).flatMap(AppModel.npub(for:))
    }

    static func npub(for key: NodeKey) -> String? {
        key.withEngineNsec { nsec in
            guard let p = FipsNodeNpub(nsec) else { return nil }
            defer { FipsNodeFreeString(p) }
            return String(cString: p)
        }
    }
}

struct RootView: View {
    @Bindable var app: AppModel
    @Environment(\.scenePhase) private var scenePhase

    /// fips-android's layout (Logen, FIPS-MAIN b0486c00): Home with the big
    /// switch, Peers and Ways to connect pushed from it, a setup card on the
    /// first start. No Link a Device and no Advanced cover: Android has neither
    /// (Logen, FIPS-MAIN 9d0910cb).
    var body: some View {
        NodeHome(app: app, node: app.node, store: app.store)
        .task { app.runDevHooks() }
        // fipsnode://trust?npub=…&name=…&from=… (TrustLink.swift): a sheet
        // asks first; nothing is added without Allow.
        .onOpenURL { app.open($0) }
        // In its own window above everything (Tron): a sheet from here would
        // not show while a Home sheet is up, and trustPrompt
        // would then block every later link.
        .onChange(of: app.trustPrompt) { _, prompt in
            if let prompt {
                TrustWindow.show(TrustSheet(prompt: prompt, onAllow: { app.allow($0) }, onClose: { app.trustPrompt = nil })
                    .preferredColorScheme(FipsNodeTheme.colorScheme))
            } else {
                TrustWindow.hide()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, app.keyProblem != nil { app.ensureKey() }
        }
    }
}

extension AppModel: NodeHomeHost {}
