import SwiftUI
import FipsRadioLanes
import FipsNodeSettings

/// The app's Bluetooth lane (app/Radio): off until switched on (the switch
/// is what asks for Bluetooth). It runs in the app, so it lives while the
/// app runs, foreground or background, and links to the node in the tunnel.
@MainActor
@Observable
final class BluetoothModel {
    static let key = "fipsNode.bluetooth"

    private(set) var status = BLELane.Status()
    var on: Bool {
        didSet {
            guard on != oldValue else { return }
            UserDefaults.standard.set(on, forKey: Self.key)
            on ? lane.start() : lane.stop()
        }
    }

    @ObservationIgnored private let lane = BLELane()

    init(defaults: UserDefaults = .standard) {
        on = defaults.bool(forKey: Self.key)
        lane.onStatus = { [weak self] s in MainActor.assumeIsolated { self?.status = s } }
        RadioWake.set { DispatchQueue.main.async { WakeHold.shared.poke() } }
        if on { lane.start() }
    }
}

/// Keeps the app running for a few seconds after radio traffic or a
/// Bluetooth event, so a packet that woke us gets relayed both ways before
/// iOS suspends us again (one background task, renewed on each poke).
@MainActor
final class WakeHold {
    static let shared = WakeHold()
    static let holdFor: TimeInterval = 8
    private var task: UIBackgroundTaskIdentifier = .invalid
    /// When the hold was last re-armed: pokes within a second of it just
    /// ride that hold, so busy traffic doesn't make a timer per packet.
    private var last = Date.distantPast
    private var ender: DispatchWorkItem?

    func poke() {
        let now = Date()
        if task != .invalid, now.timeIntervalSince(last) < 1 { return }
        last = now
        if task == .invalid {
            task = UIApplication.shared.beginBackgroundTask(withName: "fips-radio") { [weak self] in self?.end() }
        }
        ender?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.end() }
        ender = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdFor, execute: w)
    }

    private func end() {
        ender?.cancel(); ender = nil
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

struct BluetoothView: View {
    @Bindable var model: BluetoothModel
    /// Pushed from Ways to connect, inside its NavigationStack.
    var inStack = false
    private var st: BLELane.Status { model.status }

    var body: some View {
        if inStack { content } else { NavigationStack { content } }
    }

    private var content: some View {
            List {
                Section {
                    Toggle("Bluetooth nearby", isOn: $model.on)
                } footer: {
                    Text("Links this node to FIPS phones in Bluetooth range with no internet: Android phones running Myco or SITS, and iPhones with this switch on. The advert shows only that a FIPS node is here. A phone that connects learns this node's mesh npub (never your account key), so nearby devices can recognise it while this is on.")
                }
                if model.on {
                    Section("Now") {
                        row("Bluetooth", st.bluetooth)
                        row("Node", st.nodeReady ? "linked to the tunnel" : (st.nodeNote ?? "waiting"))
                        row("Advertising", st.advertising ? "yes, PSM \(st.psm.map(String.init) ?? "-")" : "no")
                        row("Scanning", st.scanning ? "yes" : "no")
                        row("Links", "\(st.links.count)")
                    }
                    if !st.links.isEmpty {
                        Section("Linked phones") {
                            ForEach(st.links, id: \.self) { n in
                                Text(n).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                    Section {
                        ForEach(Array(st.log.reversed().enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption2.monospaced())
                        }
                    } header: { Text("Log") } footer: {
                        Text("Android can't dial an iPhone yet (it doesn't read the iPhone's PSM). With the phone locked, iOS pauses the app: the link goes quiet and comes back on the next Bluetooth wake, usually within a few minutes.")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(FipsNodeTheme.page)
            .navigationTitle("Bluetooth")
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary) }
    }
}
