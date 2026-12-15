# FIPS Node (beta)

FIPS Node runs a whole [FIPS](https://github.com/jmcorgan/fips) mesh node on
an iPhone, iPad or Mac, all day, inside a system VPN (a packet tunnel). Any
app on the device can then reach other FIPS nodes by `fd…` address or by
`http://<npub>.fips/`. The app holds no Nostr Vault code and no account
keys. Its mesh key is its own, made on first launch.

- **iOS / iPadOS** (`app/`): one power switch, Link a Device, Peers, and one
  Advanced switch for every setting, the node key and the Bluetooth lane.
  A fresh install dials the public btcforplebs node with no setup.
- **Mac** (`app-mac/`): the home Mac as a full node (it routes for others)
  on one fixed UDP port, with the iPhone's screens (Home, Peers, Ways to
  connect, the trust sheet: `app-common/`), and a dot in the menu bar
  (blue on, grey off).
- **Android** is a separate repository: `fips-node-android` (not public yet).

This is a local repository with no remote, because pushing would publish it.

## Join the beta (iPhone / iPad)

The external TestFlight beta is live: build 0.1.0 (5), approved by Beta App
Review on 2026-12-11.

1. Install Apple's TestFlight app from the App Store.
2. Open the invite link on the iPhone or iPad (invite link: ask Logen) and tap
   Accept, then Install.
3. Open FIPS Node, turn on the switch and allow the VPN prompt. Bluetooth to
   Android phones is off by default; turn it on under Advanced > Bluetooth.

<p>
  <img src="docs/screenshots/home.png" width="200" alt="Home: power switch, FIPS Off, Link a Device, Peers, Advanced switch">
  <img src="docs/screenshots/peers.png" width="200" alt="Peers: the public btcforplebs node, Scan or Paste, Add by Hand">
  <img src="docs/screenshots/advanced-settings.png" width="200" alt="Advanced, Settings tab: Peers, Identity, Connection, Finding Peers, Capacity">
  <img src="docs/screenshots/advanced-bluetooth.png" width="200" alt="Advanced, Bluetooth tab: Bluetooth nearby switch and what it shares">
</p>

Home, Peers, Advanced > Settings, Advanced > Bluetooth. iPhone 17 Pro
simulator (iOS 26.5), Debug build of `f7c4c24`, 2026-12-09. The simulator
has no VPN, so the node shows Off; on a device the same screens show it
running. Also: [Advanced > Node](docs/screenshots/advanced-node.png).

## Layout

| Folder | What |
|---|---|
| `rust/` | `fipsnode`: the node as a static library with a C ABI (`include/fipsnode.h`). Engine = btcforplebs/fips `combined` (upstream master + our 3 draft PRs), pinned in `rust/engine/PIN`. See `rust/README.md`. |
| `app/` | iOS app `com.havenapp.fipsnode` + packet tunnel `.tunnel`. See `app/README.md`. |
| `app/Radio/` | `FipsRadioLanes`: the Bluetooth LE lane (runs in the app). See its README. |
| `app/Nearby/` | `FipsNodeNearby`: Find phones nearby over AWDL / hotspot (runs in the tunnel). See its README. |
| `app-common/` | The screens and parts both apps build: Home, Peers, Ways to connect, setup cards, the trust sheet, public nodes, inbound peers. |
| `app-mac/` | Mac app `com.havenapp.fipsnode.mac` + packet tunnel. See `app-mac/README.md`. |

The settings, status and key screens are sibling packages (path
dependencies, local only): `REPOS/fips-node-settings-tory`,
`REPOS/fips-node-status-tao`, `REPOS/fips-node-keys-tidy`. Checkouts must sit
next to each other in one folder for the paths to resolve.

## Build and run

Needs Xcode, `xcodegen`, and Rust (toolchain pinned in
`rust/rust-toolchain.toml`).

```sh
# Engine + library (once, or after an engine bump)
rust/engine/fetch.sh
rust/build_ios.sh            # device + simulator slices -> rust/build/ios/FipsNode.xcframework
rust/build_macos.sh          # Mac library

# iOS simulator (UI only: the simulator has no packet tunnel, the node won't start)
cd app && scripts/build.sh --sim
xcrun simctl install booted build/dd-sim/Build/Products/Debug-iphonesimulator/FipsNode.app
xcrun simctl launch booted com.havenapp.fipsnode

# iOS device (dev profiles in app/build/profiles/, not committed)
cd app && scripts/build.sh
xcrun devicectl device install app --device <udid> build/dd/Build/Products/Release-iphoneos/FipsNode.app

# Mac
cd app-mac && scripts/build.sh
ditto build/dd/Build/Products/Release/FipsNodeMac.app /Applications/FipsNodeMac.app

# Tests
cd rust && cargo test                     # real nodes over loopback UDP
cd app/Radio && swift test                # BLE wire, sessions, link rules
cd app/Nearby && swift test               # Nearby (26 tests, no radio)
cd app && xcodebuild test -scheme FipsNode -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
cd app-mac && xcodebuild test -scheme FipsNodeMac -only-testing:FipsNodeMacTests
```

The first start on a device asks for the VPN ("Add VPN Configurations"); a
person has to tap Allow. The Bluetooth switch asks for Bluetooth the same way.

## Transports

What each way of linking does today, read from the code at `f7c4c24`.
"In" means the node accepts a link a stranger starts; "out" means it dials.

| Transport | iOS / iPadOS | Mac | Where it's set | Proven on a device |
|---|---|---|---|---|
| **UDP, internet / LAN** (the main transport) | Out to configured peers. In: the engine accepts, but the port is random each start (port 0) and never advertised, and the phone stays leaf-only (`app/App/ConfigRules.swift`) | In from any peer + out, one fixed port the QR carries (`app-mac/App/MacConfigRules.swift`, `MacNodeConfig.swift`) | Advanced > Settings > Connection; peers in Peers | **Yes.** Phone ↔ Mac on the home LAN, both ways (12-08); phone and iPad on cellular to the droplet (12-09) |
| **Public droplet** `162.243.8.222:2121` (btcforplebs, UDP) | Out, when a config lists it. Not a default peer since iOS config v7 / Mac v5 (Logen 12-12): a fresh install no longer dials it, an unedited starter drops it, an edited config keeps it; add by hand | Same as iOS | Peers ("FIPS Public (btcforplebs)") | **Yes.** iPhone cellular: link 16 s cold, ping 87 ms; iPad 5G: ping avg 158 ms; iPad ↔ iPhone through it 250–300 ms (12-09) |
| **Recommended public nodes** (join.fips.network, `app-common/PublicBootstrap.swift`, port of fips-android `bootstrap.rs`) | Out. Two of the seven, picked by an FNV-1a hash of the node's npub (the same two as Android would pick), dialed `via_nostr` from their kind-37195 adverts on `wss://offchain.pub`, UDP only. The default on both (iOS starter v7, Mac v5; Nostr on as fips-android has it: enabled, nothing advertised, `configured_only`); every unedited starter upgrades to it, edited configs keep their peers | Yes, the same two picks | Peers ("FIPS test-… (join.fips.network)") | Not yet on a device |
| **Nostr rendezvous** (meet a peer through relays, then UDP hole-punch) | On, `configured_only`, nothing advertised, no local addresses shared; primal + btcforplebs relays, plus offchain.pub for reading the public nodes' adverts (`ConfigRules.swift`) | Off by rule (`MacConfigRules.swift`) | Advanced > Settings > Finding Peers | Not proven: upstream needs the other side's advert to start, and both sides advertise nothing by rule |
| **Bluetooth LE L2CAP** (Myco wire, `app/Radio/`) | Out: dials Android (Myco / sits-android) and iPhones. Advertises the FIPS service + PSM; the node's `radio` UDP instance has `accept_connections: false` (`app/Shared/RadioTransportYAML.swift`, `app/Nearby/Sources/FipsNodeNearby/RadioTransport.swift`). Runs in the app, not the tunnel | No (the Mac engine links CoreBluetooth, but the rules allow UDP only) | Advanced > Connect > Bluetooth (off by default) | **Partly.** iPad → Moto (Myco) L2CAP link held 80 s+ past the 15 s confirm (12-09). No data traffic measured. Android → iPhone does not work yet |
| **Find phones nearby: AWDL** (Apple peer-to-peer Wi-Fi, `app/Nearby/`) | Package is in the tunnel (`app/Tunnel/PacketTunnelProvider.swift`), but the app has **no switch** for it, so it stays off | No | Not exposed | Discovery works from the tunnel; **data never flows** in or out of a packet tunnel (12-09). Works from an app on screen (82/82) |
| **LAN: same Wi-Fi / hotspot** (Bonjour `_fips._udp`, TXT `npub` + `v=1` + `scope=fips-overlay-v1`, the same advert as fips-android, Myco and upstream) | **On by default** (like fips-android). Runs in the tunnel; accepts scoped and scope-less adverts, refuses other scopes (`app/Nearby/NearbyAdvert.swift`) | No | Advanced > Connect (Ways to connect) | LAN link iPad → Mac seen in a throwaway build (12-08). With fips-android: not yet tried on devices |
| **Bridge port** `127.0.0.1:4240` (another app on screen carries the hop, e.g. over Multipeer) | In from loopback only; ≤16 neighbours per run (`app/Nearby/Sources/FipsNodeNearby/BridgeControl.swift`) | No | Nothing to set; apps use it | A separate app relaying AWDL into the tunnel worked (~221 ms, ~50% loss on the radio, 12-09) |
| **TCP, Ethernet, engine BLE** | Refused: "This app only uses UDP" (`ConfigRules.swift`) | Refused (`MacConfigRules.swift`) | — | — |
| **`.fips` names** (DNS, not a link) | `http://<npub>.fips/` from any app while the tunnel is up (`rust/src/dns.rs`, tunnel `NEDNSSettings`) | Off in the starter | Advanced > Settings | Used on devices to learn a peer's key before dialing (12-09); Safari check still open |

**Inbound filter and MSS clamp** (`rust/src/filter.rs`, `rust/src/lib.rs`, iOS and Mac tunnels alike): packets from the mesh reach the device only as replies to flows it opened, from a peer the user added, or (iPhone and iPad) as a new TCP or UDP flow from any mesh node to a port an app opened with the bridge's `listen` (`docs/BRIDGE_CONTRACT.md`; the app gates who it serves, as on Android; listens clear when the tunnel restarts); pings and ICMPv6 errors about its own flows pass. "Added" is the top-level `inbound_from:` list the tunnel writes into the YAML at start and the lib takes out (`rust/src/config.rs`): the iOS app sends `peers:` minus every public node it ships (droplet, join.fips.network nodes, iris seeds; `app/App/InboundPeers.swift`), and a node must be in both lists. With no list nobody is trusted. The Mac app sends the same list (`app-mac/Shared/MacTunnelConfig.swift`). Bluetooth and LAN neighbours and the starter's public nodes can answer the phone but not open new flows to it. An outbound TCP RST opens no flow, so a peer probing closed ports can't fill the table. TCP SYNs are clamped to MSS 1220 both ways (the engine clamps nothing on an app-owned TUN). Drops are counted as `filtered_from_mesh` in the status JSON. Ported from fips-android's `tun/firewall.rs` and `tun.rs`.

Never on, on any platform: router port mapping (UPnP / NAT-PMP / PCP), damus
or nos.lol relays, and a key inside the config.

## Where development stands (2026-12-09)

**Done (on `main`)**

- Node library on upstream FIPS master + 3 draft PRs; `cargo test` green.
- iOS app: one switch, zero setup (dials two join.fips.network nodes), Link a Device (scan a
  QR or paste a `fips:` link), one Advanced switch, node key in the Keychain.
- Mac app: full node, QR for the phone, menu bar dot.
- Bluetooth LE lane, app side, with Tron's review fixed (`f7c4c24`).

**In TestFlight** (iOS, internal testers only, app "FIPS beta")

- `0.1.0 (2)`: the zero-setup app, one Advanced switch.
- `0.1.0 (3)`: adds the Bluetooth LE lane.

The Mac app is dev-signed only; it has no TestFlight record.

**Open**

- **Android → iPhone over BLE**: Android has to read the iPhone's PSM from
  the GATT characteristic, because iOS can't put service data in an advert.
  Written for sits-android and as a Myco draft PR; not yet tried on devices.
- **Background**: in the background an iPhone keeps dialing, but its advert
  moves to the overflow area, so other phones stop finding it.
- **Multi-peer**: at most 4 BLE links (`LinkBook`); never tried with more
  than one phone at once. The AWDL path is tied to an app on screen, at up to
  8 peers per Multipeer session.
- **Traffic over BLE**: the link comes up; no data has been measured over it.
- **AWDL switch**: not in the app (see the table). The LAN lane has one (Advanced > LAN, on by default).
- **Reach from outside the home**: the Mac can't be reached off the LAN; the
  droplet is the only middleman.

Android: `fips-node-android` (not public yet) (own app, same rules: leaf-only,
nothing advertised, Nearby over NSD).
