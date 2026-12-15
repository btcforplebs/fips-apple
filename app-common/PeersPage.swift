import SwiftUI
import FipsNodeSettings

/// "Add a peer": an npub and a host:port, checked by the same parser as a
/// scanned link (PeerLink), so a typed peer and a linked one are written alike.
enum PeerAdd {
    static func link(npub: String, addr: String) throws -> PeerLink {
        var c = URLComponents()
        c.scheme = "fips"
        c.path = npub.trimmingCharacters(in: .whitespacesAndNewlines)
        c.queryItems = [URLQueryItem(name: "udp", value: addr.trimmingCharacters(in: .whitespacesAndNewlines))]
        guard let text = c.string else { throw PeerLink.ParseError.notAPeerLink }
        return try PeerLink.parse(text)
    }
}

/// Peers, after fips-android's PeersScreen: who the node is linked to now,
/// each with every path fips holds to it; the public nodes; the peers added
/// by hand; and a form to add one. The Mac (app-mac) shows the same page with
/// its own back action.
struct PeersPage: View {
    let node: NodeModel
    let store: ConfigStore
    var back: (() -> Void)? = nil
    /// "Not saved": a peer the rules refused still shows in the list, so
    /// say why here too (Home's banner is behind this page).
    var configProblem: String? = nil
    @State private var npub = ""
    @State private var addr = ""
    @State private var problem: String?

    private var handAdded: [FipsNodeSettings.Peer] {
        store.peers.filter { !PublicPeers.isPublic($0.npub) }
    }

    var body: some View {
        Page("Peers", back: back) {
            if let configProblem { Banner(text: "Not saved: \(configProblem)") }
            Panel("Linked now") {
                if !node.running {
                    Quiet("The node is off.")
                } else if node.peers.isEmpty {
                    Quiet(PeersWords.noPeersYet)
                } else {
                    let rows = node.peers.enumerated().sorted { a, b in
                        a.element.connected != b.element.connected ? a.element.connected : a.offset < b.offset
                    }.map(\.element)
                    ForEach(Array(rows.enumerated()), id: \.element.id) { i, p in
                        if i > 0 { Divider().overlay(FipsNodeTheme.border) }
                        PeerRow(peer: p, alias: alias(p))
                    }
                }
            }

            Panel("Public nodes") {
                Quiet(PeersWords.publicNodes)
                let publics = PublicPeers.inConfig(store.peers)
                if publics.isEmpty { Quiet("None in your config.") }
                ForEach(publics, id: \.npub) { e in
                    HStack(spacing: 10) {
                        LinkDot(on: node.peers.contains { $0.npub.lowercased() == e.npub && $0.connected })
                        Text(e.name).font(.subheadline).foregroundStyle(FipsNodeTheme.textPrimary)
                        Spacer(minLength: 8)
                        Text(NodeFormat.short(e.npub)).font(.caption).foregroundStyle(FipsNodeTheme.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            Panel("Added by hand") {
                if handAdded.isEmpty {
                    Quiet("None. Add a node you know the address of.")
                }
                ForEach(handAdded) { p in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.alias.isEmpty ? NodeFormat.short(p.npub) : p.alias)
                                .font(p.alias.isEmpty ? FipsNodeTheme.mono(.footnote) : .subheadline)
                                .foregroundStyle(FipsNodeTheme.textPrimary)
                            Text(p.addresses.first?.addr ?? "Found through Nostr")
                                .font(.caption).foregroundStyle(FipsNodeTheme.textSecondary)
                        }
                        Spacer(minLength: 8)
                        Button { remove(p) } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }
                        .foregroundStyle(FipsNodeTheme.textSecondary)
                        .macPlainButton()
                        .accessibilityLabel("Remove \(p.alias.isEmpty ? "peer" : p.alias)")
                    }
                }
            }

            Panel("Add a peer") {
                Field(label: "npub", text: $npub)
                Field(label: "Address (host:port)", text: $addr)
                if let problem { Text(problem).font(.footnote).foregroundStyle(FipsNodeTheme.red) }
                Button("Add", action: add)
                    .buttonStyle(FilledButtonStyle())
                    .disabled(npub.trimmingCharacters(in: .whitespaces).isEmpty || addr.trimmingCharacters(in: .whitespaces).isEmpty)
                Quiet("Saved peers are dialled every time the node starts.")
            }
        }
        .onAppear { node.start() }
        .onDisappear { node.stop() }
    }

    private func alias(_ p: LinkedPeer) -> String? {
        if let name = PublicPeers.name(p.npub) { return name }
        if let a = store.peers.first(where: { $0.npub.lowercased() == p.npub.lowercased() })?.alias, !a.isEmpty { return a }
        return p.displayName.isEmpty || p.displayName.hasPrefix("npub") ? nil : p.displayName
    }

    private func add() {
        do {
            let link = try PeerAdd.link(npub: npub, addr: addr)
            store.setPeers(link.merged(into: store.peers))
            npub = ""; addr = ""; problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func remove(_ p: FipsNodeSettings.Peer) {
        store.setPeers(store.peers.filter { $0.npub.lowercased() != p.npub.lowercased() })
    }
}

/// The words that name the device: this phone, or (app-mac) this Mac.
enum PeersWords {
    #if os(macOS)
    static let noPeersYet = "No peers yet. Nodes on this network are found by themselves."
    static let publicNodes = "Public FIPS nodes this Mac dials by default, over UDP. They see this Mac's IP address, not what it sends."
    #else
    static let noPeersYet = "No peers yet. Nodes on this Wi-Fi are found by themselves."
    static let publicNodes = "Public FIPS nodes this phone dials by default, over UDP, or TCP where UDP is blocked. They see this phone's IP address, not what it sends."
    #endif
}

/// One peer: alias (or npub) and ping, its link times, then every path.
private struct PeerRow: View {
    let peer: LinkedPeer
    let alias: String?

    var body: some View {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                LinkDot(on: peer.connected)
                Text(alias ?? NodeFormat.short(peer.npub))
                    .font(.subheadline.weight(.medium)).foregroundStyle(FipsNodeTheme.textPrimary).lineLimit(1)
                Spacer(minLength: 8)
                if let r = peer.srttMs { Text(NodeFormat.ms(r)).font(.subheadline).foregroundStyle(FipsNodeTheme.textPrimary) }
            }
            let line = [
                alias.map { _ in NodeFormat.short(peer.npub) },
                peer.authenticatedAtMs > 0 ? "up \(NodeFormat.duration(nowMs.subtractingClamped(peer.authenticatedAtMs) / 1000))" : nil,
                peer.lastSeenMs > 0 ? "seen \(NodeFormat.duration(nowMs.subtractingClamped(peer.lastSeenMs) / 1000)) ago" : nil,
            ].compactMap { $0 }.joined(separator: " · ")
            if !line.isEmpty {
                Text(line).font(.caption).foregroundStyle(FipsNodeTheme.textSecondary).lineLimit(1)
                    .padding(.leading, 16)
            }
            VStack(spacing: 2) {
                ForEach(Array(PeerPaths.shown(peer).enumerated()), id: \.offset) { _, path in
                    PathRow(path: path, address: path.active ? (path.addr.isEmpty ? peer.transportAddr : path.addr) : nil)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// One transport to a peer: glyph, name and state, its round trip; then
/// fips's numbers for it. The active one sits on a lit band.
private struct PathRow: View {
    let path: PeerPath
    let address: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: path.glyph).frame(width: 22)
                .foregroundStyle(path.active ? FipsNodeTheme.cyanBright : FipsNodeTheme.cyan)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(path.title).font(.subheadline).foregroundStyle(FipsNodeTheme.textPrimary).lineLimit(1)
                    if let tag = path.tag {
                        Text(tag.word).font(.caption)
                            .foregroundStyle(path.active ? FipsNodeTheme.cyan : tag.warn ? FipsNodeTheme.amber : FipsNodeTheme.textSecondary)
                    }
                    if path.role == "backup" {
                        Text("backup").font(.caption).foregroundStyle(FipsNodeTheme.textSecondary)
                    }
                }
                let detail = PeerPath.detail(etx: path.etx, score: path.score, address: address)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(FipsNodeTheme.textSecondary).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text(path.minRttMs.map { "\($0) ms" } ?? "—").font(.footnote)
                .foregroundStyle(path.active ? FipsNodeTheme.textPrimary : FipsNodeTheme.textSecondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background {
            if path.active {
                RoundedRectangle(cornerRadius: 8).fill(FipsNodeTheme.cyan.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(FipsNodeTheme.cyan.opacity(0.5), lineWidth: 1))
            }
        }
        .opacity(path.active ? 1 : path.state == "dead" ? 0.5 : 0.85)
        .accessibilityElement(children: .combine)
    }
}

/// An outlined text field with its label above (Android's OutlinedTextField).
private struct Field: View {
    let label: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(focused ? FipsNodeTheme.cyan : FipsNodeTheme.textSecondary)
            TextField("", text: $text)
                .font(FipsNodeTheme.mono(.footnote))
                .foregroundStyle(FipsNodeTheme.textPrimary)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #else
                .textFieldStyle(.plain)
                #endif
                .autocorrectionDisabled()
                .focused($focused)
                .padding(.horizontal, 12).frame(minHeight: 44)
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(focused ? FipsNodeTheme.cyan : FipsNodeTheme.border, lineWidth: 1))
                .accessibilityLabel(label)
        }
    }
}

private extension UInt64 {
    func subtractingClamped(_ other: UInt64) -> UInt64 { self > other ? self - other : 0 }
}
