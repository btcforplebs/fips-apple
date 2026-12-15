import SwiftUI
import FipsNodeStatus
import FipsNodeSettings

// Home's parts that the iPhone and the Mac share (NodeHome on iOS,
// app-mac MacHome): the node as Home and Peers read it, the power ring and
// the stats strip.

/// What the home and the Peers page read from the running node, every 2 s
/// while one is on screen: node status, then show_peers with its paths.
@MainActor
@Observable
final class NodeModel {
    private(set) var running = false
    private(set) var busy = false
    /// The user just switched it off (a busy tunnel is then stopping).
    private(set) var turningOff = false
    private(set) var npub: String?
    private(set) var uptimeS: UInt64?
    /// The engine's guess at how many nodes the whole mesh holds
    /// (show_status `estimated_mesh_size`); nil until it has one.
    private(set) var meshSize: UInt64?
    private(set) var peers: [LinkedPeer] = []
    /// The last on/off that failed, shown until the next tap.
    var problem: String?

    @ObservationIgnored private let source: () -> (any StatusSource)?
    @ObservationIgnored private let engine: () -> (any FipsNodeEngine)?
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var watchers = 0

    init(source: @escaping () -> (any StatusSource)?, engine: @escaping () -> (any FipsNodeEngine)?) {
        self.source = source
        self.engine = engine
    }

    var linked: Int { peers.filter(\.connected).count }
    var changing: Bool { busy }
    var shownOn: Bool { running || (busy && !turningOff) }

    func start() {
        watchers += 1
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stop() {
        watchers = max(0, watchers - 1)
        if watchers == 0 { poll?.cancel(); poll = nil }
    }

    func refresh() async {
        guard let source = source(), let data = try? await source.nodeStatusJSON(),
              let node = try? StatusParser.nodeStatus(data) else { return }
        running = node.running
        busy = node.busy ?? false
        if !busy { turningOff = false }
        npub = node.npub
        uptimeS = node.uptimeS
        if running, let raw = try? await source.control(StatusSourceCommand.peers) {
            peers = PeerPaths.parse(raw)
        } else if !running {
            peers = []
        }
        if running, let raw = try? await source.control(MeshSize.command) {
            meshSize = MeshSize.parse(raw)
        } else if !running {
            meshSize = nil
        }
    }

    func set(_ on: Bool) async {
        guard let engine = engine() else { return }
        problem = nil
        turningOff = !on
        busy = true
        do { try await engine.setRunning(on) } catch { problem = error.localizedDescription }
        await refresh()
    }
}

/// The mesh's size as the engine estimates it, from show_status (the
/// tunnel passes show_* through). fipstop shows it as `~N`.
enum MeshSize {
    static let command = "show_status"

    /// `estimated_mesh_size` from the bare data or the {"status","data"}
    /// envelope; nil when absent, null or not a count.
    static func parse(_ data: Data) -> UInt64? {
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let inner = obj["data"] as? [String: Any] { obj = inner }
        guard let n = obj["estimated_mesh_size"] as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue >= 0 else { return nil }
        return n.uint64Value
    }

    /// Home's line: "Mesh: ~870 nodes".
    static func line(_ n: UInt64) -> String { "Mesh: ~\(n) node\(n == 1 ? "" : "s")" }
}

/// The amber line at the top for a config or key problem.
struct Banner: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote).foregroundStyle(FipsNodeTheme.amber)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(FipsNodeTheme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Android's power button: a 160 pt ring, cyan and glowing when on, a
/// spinner while it changes.
struct PowerRing: View {
    let on: Bool
    let changing: Bool
    let stopping: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(FipsNodeTheme.page.opacity(0.85))
                Circle().strokeBorder(on || changing ? FipsNodeTheme.cyan : FipsNodeTheme.border, lineWidth: 5)
                if changing {
                    ProgressView().controlSize(.large).tint(FipsNodeTheme.cyan)
                } else {
                    Image(systemName: "power")
                        .font(.system(size: 60, weight: .regular))
                        .foregroundStyle(on ? FipsNodeTheme.cyanBright : FipsNodeTheme.textSecondary)
                }
            }
            .frame(width: 160, height: 160)
            .shadow(color: on ? FipsNodeTheme.cyan.opacity(0.55) : .clear, radius: 28)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(changing)
        .animation(.easeInOut(duration: 0.2), value: on)
        .accessibilityLabel(on ? "Turn FIPS off" : "Turn FIPS on")
        .accessibilityValue(stopping && changing ? "Turning off" : changing ? "Turning on" : on ? "On" : "Off")
        .accessibilityIdentifier("fipsSwitch")
    }
}

/// The numbers in one strip: one panel, a cell each, thin dividers.
struct StatsStrip: View {
    struct Stat: Hashable { let label: String; let value: String }
    let stats: [Stat]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(stats.enumerated()), id: \.element) { i, s in
                if i > 0 { Rectangle().fill(FipsNodeTheme.border).frame(width: 0.5) }
                VStack(spacing: 2) {
                    Text(s.value).font(.headline).foregroundStyle(FipsNodeTheme.textPrimary).lineLimit(1)
                    Text(s.label).font(.caption2).foregroundStyle(FipsNodeTheme.textSecondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 6)
                .accessibilityElement(children: .combine)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 10)
        .background(FipsNodeTheme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
