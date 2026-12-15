# FIPS Node (beta) for Mac

The home Mac as a full FIPS node, so the iPhone's FIPS Node can link to it.
App `com.havenapp.fipsnode` + packet tunnel app extension
`com.havenapp.fipsnode.tunnel` (NEPacketTunnelProvider), team from `DEVELOPMENT_TEAM` (env): the
iOS app's IDs, because App Store Connect app "FIPS beta" is a universal
purchase with a Mac version. Both targets are sandboxed
(`App/FipsNodeMac.entitlements`, `Tunnel/FipsNodeMacTunnel.entitlements`).
TestFlight: `scripts/testflight.sh` archives and exports a signed .pkg
(automatic signing, ASC API key), then
`xcrun altool --upload-app -t macos -f build/export/FipsNodeMac.pkg --apiKey … --apiIssuer …`.
Dev builds: `scripts/build.sh`.

The window shows the iPhone's screens, Mac-sized (Logen, FIPS-DNS
45638b32: "it doesn't have the work we did on the iphone"). Home, Peers, Ways
to connect, the setup cards and the trust sheet live in `../app-common`, which
both apps build; NodeHome takes either app's model (`NodeHomeHost`). Pages
push on Home's NavigationStack with the drawn back arrow (Escape or
Command-[ also go back). Only the words that name the device differ
(`#if os(macOS)`: "Click", "this Mac").

- **Home**: the iPhone's: the power ring over the mesh, "FIPS is on/off",
  "Mesh: ~N nodes", the stats strip (Peers · Up · Best ping), the npub with
  copy, Peers, Ways to connect, Apps using this node. The first click shows
  the setup cards (Local network while the LAN switch is on, then VPN),
  skipped on a Mac that already has a saved config.
- **Peers**: the iPhone's page: linked now with every path, public nodes,
  added by hand, Add a peer.
- **Ways to connect**: the iPhone's page without the Bluetooth row (no
  Bluetooth on the Mac): the LAN switch (Bonjour `_fips._udp` advert + browse
  in the tunnel, `app/Nearby` NearbyService, on by default), under it where
  this Mac listens on its fixed UDP port (`App/MacWays.swift`), then the
  internet ways.
- **fipsnode://trust**: the iPhone's confirm sheet (`../app-common/TrustLink.swift`,
  `TrustSheet.swift`), checked against the Mac rules; nothing is added
  without Allow.
- No Link your iPhone QR and no Advanced (Node, Settings, Key): the iPhone
  has neither. The mesh key is made silently on first launch, in Keychain
  group `<team>.com.havenapp.fipsnode.mac.shared`; it is never an
  account key.

## Rules: the iPhone's (Logen f14d9814, 12-12: "mac should act like phone does")

`App/MacConfigRules.swift`, checked on save and before every start, are the
iPhone's rules (`../app/App/ConfigRules.swift`) with two Mac differences: a
full node (not leaf-only), and UDP on one **fixed** port (the QR carries it).
Nostr rendezvous answers only configured peers (`policy: configured_only`),
nothing is advertised (`advertise: false`, no `advertise_on_nostr`/`public`),
no local candidates; no key in the config, no damus or nos.lol, and no router
port mapping (UPnP, NAT-PMP, PCP). Nostr may also be off.

This replaces Logen's earlier B for the Mac (Nostr off so the home IP never
reaches relays). With Nostr on, as on the iPhone, the Mac sends its
candidates to configured peers in DMs through relays.

Config v3 (`App/MacConfigUpgrade.swift`, Logen 3a63e4dc): the droplet
(`PublicNodes.middle`) dialed directly, and the iPhone's link timers
(`../app-common/PhoneTimers.swift`). Config v4 (Tod 12-12): every Mac config
moves to the iPhone's defaults: Nostr on, offchain.pub as an advert relay,
and the two join.fips.network public nodes `PublicBootstrap` picks for this
node's npub (dialed `via_nostr`). An unedited v3 starter becomes the v4
starter word for word; an edited config keeps its peers and values, rewritten
through Yams (comments go). With no npub yet (Keychain locked) the config
waits at v3 and upgrades on a later launch.

Config v5 (Tod 12-12, Logen FIPS-MAIN c17e4af6): join.fips.network by
default and no droplet, as the iPhone's v7. The starter is v4 without the
droplet; every unedited starter (v1/v2/v3/v4, or the peerless base a Mac
with a locked Keychain gets first) becomes it on the same port, and an
edited config keeps its peers, droplet included.

## Build

```sh
../rust/build_macos.sh             # engine/fetch.sh first if engine/src is missing
scripts/build.sh                   # signed app in build/dd/Build/Products/Release
FIPS_PKGS=/path/to/detached scripts/build.sh   # build against fixed sibling commits
ditto build/dd/Build/Products/Release/FipsNodeMac.app /Applications/FipsNodeMac.app
open -a /Applications/FipsNodeMac.app --args -autostart YES   # turn FIPS on at launch
open -a /Applications/FipsNodeMac.app --args -snapshot /tmp/snap -tabs home,peers,ways,setup   # PNGs (Debug: add -waysDemo YES), no Screen Recording needed
open -a /Applications/FipsNodeMac.app --args -snapshot /tmp/snap -tabs menubar     # menu bar dot + panel PNGs
```

Profiles: Mac dev profiles from the portal (bundle ids 35335MFB6K / QDDFQX2MNH,
profiles 4CVF625XXP / NCFS5DHFF7, device LogeBook Pro), fetched with the ASC
API into `build/profiles/{app,tunnel}.provisionprofile` (not committed). The
first start shows the macOS "add VPN configurations" prompt, which needs a
person at the Mac.

Traps: the Mac engine carries the CoreBluetooth BLE transport, so both targets
link CoreBluetooth. `rust/build_macos.sh` keeps build-time deps unstripped,
because a stripped proc-macro dylib fails dyld on macOS 27. The tunnel
extension is sandboxed (macOS requires it); the app is not, so `-snapshot`
can write anywhere.

## Bridge and .fips names

The tunnel opens the bridge on `127.0.0.1:4240`: the client contract
(`status`, `resolve`) and `listen` / `unlisten`, but no `hello`/`dial`/`linked`
(no app may make the Mac's node dial). It answers `<npub>.fips` like the iOS
tunnel (`docs/BRIDGE_CONTRACT.md`). A config saved by the first Mac starter
(`dns.enabled: false`) is turned on once (`App/MacDNSUpgrade.swift`).

`listen` on the Mac opens only a port a FIPS-aware app serves on the node's
mesh address (`app/Nearby` MeshPortGate): any local process can reach the
bridge and name any app, so the bridge looks at who holds the port. A server
on every IPv6 address (AirPlay Receiver on `[::]:7000` and `[::]:5000`, dev
servers on `[::]`) is refused; a socket bound to the `fd…` mesh address is
allowed and required. Held ports are checked again every 2 s and closed when
the app's socket is gone or a wildcard server appears.

## Menu bar

A small dot sits in the menu bar: light blue (#5ab7e0) while the node is on,
grey while it is off. Its panel has the on/off switch, the direct peer count
(`show_peers`), Open window and Quit. Closing the window
keeps the app in the menu bar (no Dock icon). Quit turns the node off first,
so FIPS never runs with no dot to show it.
Tests: `xcodebuild test -scheme FipsNodeMac -only-testing:FipsNodeMacTests`.
