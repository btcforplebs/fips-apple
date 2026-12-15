import SwiftUI
import FipsNodeStatus
import FipsNodeSettings
import FipsNodeNearby

/// What Home needs from the app: the iPhone's AppModel or the Mac's
/// MacAppModel. Both apps show this same Home (Logen, FIPS-DNS 45638b32).
@MainActor
protocol NodeHomeHost: AnyObject {
    var nearby: NearbyModel! { get }
    /// Where Home, Peers and Ways to connect read the node.
    var waysSource: StatusSource { get }
    /// The config the node runs.
    var savedYAML: String { get }
    var configProblem: String? { get }
    var keyProblem: String? { get }
    #if os(iOS)
    /// The Bluetooth lane (the Mac has none).
    var bluetooth: BluetoothModel { get }
    #endif
    /// A line under Ways to connect's LAN row: the Mac's fixed port. Nil on iOS.
    var lanNote: String? { get }
}

extension NodeHomeHost {
    var lanNote: String? { nil }
}

/// Home, after fips-android's HomeScreen: one big switch over the mesh. Under
/// it, the node's state, the numbers it reports (a number it has not given is
/// left out, never shown as 0), who this node is, then the pages.
/// Under the pages, the apps that use this node, as on fips-android's Apps
/// screen. No gear and no
/// Advanced cover: Android has neither (Logen, FIPS-MAIN 9d0910cb).
struct NodeHome<App: NodeHomeHost>: View {
    let app: App
    let node: NodeModel
    let store: ConfigStore
    @State private var path: [HomePage] = []
    @State private var setup: [SetupStep]?
    @State private var setupTotal = 0
    @State private var scrollToApps = false
    @State private var bridgeApps = BridgeAppsModel()
    /// Home's end (the apps): `-fipsNode.openPage apps`.
    private static var endAnchor: String { "homeEnd" }
    @AppStorage(SetupStep.doneKey) private var setupDone = false

    enum HomePage: Hashable { case peers, ways }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                TopBar()
                ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        if let banner { Banner(text: banner).padding(.bottom, 12) }
                        PowerRing(on: node.shownOn, changing: node.changing, stopping: node.turningOff) { toggle() }
                            .frame(maxWidth: .infinity)
                            .frame(height: 264)
                            // In the background so its fixed size never widens the column.
                            .background {
                                MeshBackground(linked: node.running && node.linked > 0, centerY: 0.5)
                                    .frame(width: 420, height: 320)
                                    .animation(.easeInOut(duration: 0.6), value: node.running && node.linked > 0)
                            }

                        Text(title)
                            .font(.title2.weight(.semibold)).foregroundStyle(FipsNodeTheme.textPrimary)
                            .padding(.top, 18)
                            .contentTransition(.opacity)
                            .accessibilityIdentifier("statusLine")
                        if let subtitle {
                            Text(subtitle).font(.callout).foregroundStyle(FipsNodeTheme.textSecondary).padding(.top, 4)
                        }
                        if node.running, let n = node.meshSize {
                            Text(MeshSize.line(n)).font(.callout).foregroundStyle(FipsNodeTheme.textSecondary)
                                .padding(.top, 4)
                                .accessibilityIdentifier("meshSize")
                        }
                        if let problem = node.problem {
                            Text(problem).font(.footnote).foregroundStyle(FipsNodeTheme.amber)
                                .multilineTextAlignment(.center).padding(.top, 6)
                        }
                        Spacer().frame(height: 22)

                        VStack(spacing: 10) {
                            if node.running {
                                StatsStrip(stats: stats)
                                if let npub = node.npub {
                                    CopyRow(label: "Address (npub)", value: npub, shown: NodeFormat.short(npub))
                                        .padding(.horizontal, 14).padding(.vertical, 2)
                                        .background(FipsNodeTheme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                            }
                            LinkRow(label: "Peers", hint: peersHint) { path.append(.peers) }
                                .accessibilityIdentifier("peersRow")
                            LinkRow(label: "Ways to connect", hint: waysHint) { path.append(.ways) }
                                .accessibilityIdentifier("waysRow")
                        }

                        Spacer().frame(height: 22)
                        AppsPanel(apps: bridgeApps.apps)
                            .id(Self.endAnchor)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, node.running ? 0 : 20)
                    .padding(.bottom, 16)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                    .animation(.easeInOut(duration: 0.25), value: node.running)
                }
                .onChange(of: scrollToApps) { _, go in
                    if go { withAnimation { scroll.scrollTo(Self.endAnchor, anchor: .bottom) } }
                }
                }
            }
            .background(FipsNodeTheme.page.ignoresSafeArea())
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .navigationDestination(for: HomePage.self) { page in
                switch page {
                case .peers:
                    PeersPage(node: node, store: store, configProblem: app.configProblem)
                case .ways:
                    #if os(iOS)
                    WaysToConnectView(nearby: app.nearby, bluetooth: app.bluetooth,
                                      model: WaysModel(source: app.waysSource), yaml: app.savedYAML)
                    #else
                    WaysToConnectView(nearby: app.nearby, model: WaysModel(source: app.waysSource),
                                      yaml: app.savedYAML, lanNote: app.lanNote)
                    #endif
                }
            }
        }
        .overlay {
            if let step = setup?.first {
                SetupCard(step: step, index: setupTotal - (setup?.count ?? 0), count: setupTotal,
                          onAllow: { allow(step) }, onSkip: { nextStep() })
            }
        }
        // Started outside the ring (iOS Settings, on-demand): the cards have
        // nothing left to ask first, so ask Local Network now (Tron L3).
        .onChange(of: node.running) { _, running in
            if running, !setupDone { setupDone = true; app.nearby.askPermissionIfLANOn() }
        }
        .onAppear { node.start() }
        // Who has said hello on the bridge, while the node runs.
        .task(id: node.running) {
            while node.running, !Task.isCancelled {
                await bridgeApps.read(app.waysSource)
                try? await Task.sleep(for: .seconds(5))
            }
        }
        // After the first layout: a path set in the stack's first onAppear can
        // be dropped before the stack is up.
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            openForStills()
        }
        .onDisappear { node.stop() }
        .onReceive(NotificationCenter.default.publisher(for: .fipsNodeOpenPage)) { note in
            open(note.object as? String)
        }
    }

    // MARK: Text

    private var title: String {
        if node.busy { return node.turningOff ? "Turning off…" : "Turning on…" }
        return node.running ? "FIPS is on" : "FIPS is off"
    }

    private var subtitle: String? {
        if node.busy { return nil }
        if !node.running { return HomeWords.join }
        if node.linked == 0 && store.peers.isEmpty { return "Looking for nodes on this Wi-Fi" }
        if node.linked == 0 { return "Looking for peers" }
        return nil
    }

    private var banner: String? {
        #if DEBUG
        // Stills: the demo node stands in for the real one (and its key).
        if UserDefaults.standard.bool(forKey: "waysDemo") { return nil }
        #endif
        if let p = app.configProblem { return "Not saved: \(p)" }
        if let p = app.keyProblem { return "Node key: \(p)" }
        return nil
    }

    private var peersHint: String {
        if node.running { return "\(node.linked) linked" }
        let n = store.peers.count
        return n > 0 ? "\(n) added" : "Add a peer"
    }

    private var waysHint: String {
        let lanBlocked = LaneBlocker.lan(on: app.nearby.lan, localNetworkDenied: app.nearby.localNetworkDenied) != nil
        #if os(iOS)
        return HomeWords.waysHint(lan: app.nearby.lan, bluetooth: app.bluetooth.on, needsAttention: lanBlocked
            || LaneBlocker.bluetooth(on: app.bluetooth.on, state: app.bluetooth.status.bluetooth) != nil)
        #else
        return HomeWords.waysHint(lan: app.nearby.lan, bluetooth: nil, needsAttention: lanBlocked)
        #endif
    }

    private var stats: [StatsStrip.Stat] {
        var out = [StatsStrip.Stat(label: "Peers", value: "\(node.linked)")]
        if let up = node.uptimeS { out.append(.init(label: "Up", value: NodeFormat.duration(up))) }
        if let best = PeerPaths.bestRTT(node.peers) { out.append(.init(label: "Best ping", value: NodeFormat.ms(best))) }
        return out
    }

    // MARK: The switch and the first start

    private func toggle() {
        if node.shownOn { Task { await node.set(false) }; return }
        if !setupDone {
            let steps = SetupStep.steps(lanOn: app.nearby.lan)
            setupTotal = steps.count
            setup = steps
            return
        }
        Task { await node.set(true) }
    }

    private func allow(_ step: SetupStep) {
        switch step {
        case .localNetwork: app.nearby.askPermissionIfLANOn()
        case .vpn: break // the start below brings iOS's VPN prompt
        }
        nextStep()
    }

    /// Past one card (allowed or skipped): the next, or the start.
    private func nextStep() {
        let rest = Array((setup ?? []).dropFirst())
        if !rest.isEmpty { setup = rest; return }
        setup = nil
        setupDone = true
        Task { await node.set(true) }
    }

    /// Debug stills: `-fipsNode.openPage peers|ways|apps|setup`.
    /// Launch arguments only reach a NEW process: on a device, launch with
    /// `devicectl device process launch --terminate-existing …`, or a FIPS
    /// Node already running just comes to the front on Home. Once per process.
    private func openForStills() {
        #if DEBUG
        guard !HomeStills.opened else { return }
        HomeStills.opened = true
        open(UserDefaults.standard.string(forKey: "fipsNode.openPage"))
        #endif
    }

    /// One page by name (stills): home, peers, ways, apps, setup.
    private func open(_ page: String?) {
        switch page {
        case "home"?: path = []; setup = nil
        case "peers"?: path = [.peers]
        case "ways"?: path = [.ways]
        case "apps"?: path = []; scrollToApps = false; Task { scrollToApps = true }
        case "setup"?:
            path = []
            let steps = SetupStep.steps(lanOn: app.nearby.lan)
            let skip = UserDefaults.standard.integer(forKey: "fipsNode.setupStep")
            setupTotal = steps.count
            setup = Array(steps.dropFirst(min(skip, steps.count - 1)))
        default: break
        }
    }
}

extension Notification.Name {
    /// The Mac's `-snapshot` (app-mac Snapshot.swift) opens Home's pages by name.
    static let fipsNodeOpenPage = Notification.Name("fipsNode.openPage")
}

/// Once per process, for every Home (a generic type has no static stored properties).
@MainActor private enum HomeStills { static var opened = false }

/// Home's words that differ by device. Pure, so they are tested.
enum HomeWords {
    #if os(macOS)
    static let join = "Click to join the mesh"
    #else
    static let join = "Tap to join the mesh"
    #endif

    /// Ways to connect's hint: the nearby lanes that are on. `bluetooth` is
    /// nil where there is no Bluetooth lane (the Mac).
    static func waysHint(lan: Bool, bluetooth: Bool?, needsAttention: Bool) -> String {
        var on: [String] = []
        if lan { on.append("LAN") }
        if bluetooth == true { on.append("Bluetooth") }
        let lanes = bluetooth == nil ? 1 : 2
        let text = on.isEmpty ? "Internet only" : on.count == lanes && lanes > 1 ? "All on" : on.joined(separator: ", ")
        return needsAttention ? "\(text) · needs attention" : text
    }
}

/// Home's top bar: the name, as fips-android's Home has it.
private struct TopBar: View {
    var body: some View {
        HStack {
            Text("FIPS Node").font(.title3.weight(.semibold)).foregroundStyle(FipsNodeTheme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.leading, 20).padding(.trailing, 8)
        .frame(height: 52)
    }
}
