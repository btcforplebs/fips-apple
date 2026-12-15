# FipsNodeNearby: Find phones nearby

Two lanes. **LAN** (same Wi-Fi or hotspot): on by default, like
fips-android, with its own switch (Advanced > LAN). **AWDL**: off by
default, no app switch yet. The advert is fips-android's / upstream's:
TXT `npub` + `v=1` + `scope=fips-overlay-v1`; adverts with that scope or none
are accepted, any other scope is skipped. When on, the node links straight to FIPS devices in Wi-Fi
range with no internet: over Apple peer-to-peer Wi-Fi (AWDL, iPhone/iPad/Mac)
or a hotspot / shared Wi-Fi (Android). Ported from Nostr Vault's NearbyLink
(haven #3315 f5dbc6783, hotspot #3321 c1ec25faa), and it speaks the same
advert, so it also finds Nostr Vault phones on iOS and Android.

- The advert goes out on the local link only: Bonjour `_fips._udp`, TXT
  `npub` (the MESH npub, never an account key) + `v=1` + `scope=fips-overlay-v1`, random `fn-xxxxxxxx`
  service name. No IP, port or device name. Nothing goes to relays.
- The engine's UDP socket can't reach `awdl0`, so each AWDL peer gets a
  loopback relay `127.0.0.1:<port>`, and the node is told the peer is there.
  On a hotspot the node's own `0.0.0.0` socket reaches the peer directly.
- No Rust patch. fipsnode's `connect` control (upstream `api_connect`:
  manual, no redial, not via Nostr) is the nvfips `connect` /
  `connect_local` pair. The address rules live in `FipsNodeEngine`: AWDL may
  hand the node only `127.0.0.1:<a port one of OUR relays opened>`; hotspot only
  private or link-local IPv4 literals (no names, `.0`/`.255`, multicast,
  IPv6, `::ffff:`). Tom agreed (nv-fips 6273f13b).
- It runs in the packet tunnel, next to the node, so it lives as long as the
  node does. The app only flips the switch and reads the status line.

`swift test` here runs everything but the radio (26 tests, no Rust build).

## Hook (for the app/ owner)

1. `project.yml`: `packages: FipsNodeNearby: { path: Nearby }`; add
   `- package: FipsNodeNearby` to BOTH `FipsNode` and `FipsNodeTunnel`.
2. `Tunnel/Info.plist` AND the app's Info.plist (the NSBonjourServices trap:
   a browse for a type not listed fails with NoAuth -65555, silently):

   ```xml
   <key>NSBonjourServices</key><array><string>_fips._udp</string></array>
   ```

   App only: `INFOPLIST_KEY_NSLocalNetworkUsageDescription: "Find phones
   nearby links this node to FIPS devices in Wi-Fi range."`. The app's
   browse when the switch turns on is what asks; the tunnel can't show the
   prompt.
3. `PacketTunnelProvider`:

   ```swift
   import FipsNodeNearby
   lazy var nearby = NearbyService(node: NearbyNode(
       statusJSON: { FipsNodeStatusJSON().map { p in defer { FipsNodeFreeString(p) }; return Data(String(cString: p).utf8) } },
       control: { cmd, params, ms in
           var out: UnsafeMutablePointer<CChar>?
           let rc = FipsNodeControl(cmd, params, ms, &out)
           defer { FipsNodeFreeString(out) }
           return (rc, out.map { String(cString: $0) } ?? "")
       }))
   // startTunnel, after completionHandler(nil):
   NearbyLog.sink = { LogRing.shared.append($0) }; nearby.nodeStarted()
   // stopTunnel, before FipsNodeStop():
   nearby.nodeStopped()
   // handleAppMessage, first line:
   if nearby.handle(messageData, reply: completionHandler) { return }
   ```
4. (Waits for Tao's home in S2; steps 1-3 landed on fips-node-ios-tal-nearby.) App: `NearbyModel(send:)` over TunnelSource's sendProviderMessage (raw
   bytes; NearbyReply comes back), and `NearbySwitch(model:)` on the home
   screen. Home is FipsNodeStatus's PowerHomeView, so it needs a slot there
   (for example `FipsNodeStatusRoot(source:, homeAccessory:)`).

## Still to prove on a device

- AWDL from inside the packet tunnel (no app on screen) and Local Network
  privacy for the extension. If AWDL won't come up in the extension, the
  same package runs in the app instead (only while it's on screen, as NV).
- The extension's `0.0.0.0` socket reaching `172.20.10.x` over `bridge100`.
- Memory: the tunnel was 31.8 of 50 MB before this.

## Bridge port (127.0.0.1:4240) — apps that carry the radio hop

An app open on screen (e.g. DTC Events, over Multipeer) can carry the node's
links to nearby phones without any pasting. `BridgeControlService` runs in the
tunnel next to the node, on a fixed loopback UDP port, loopback senders only:

- `{"v":1,"op":"hello"}` → `{"v":1,"op":"node","running":true,"npub":<MESH npub>,"udp":<engine port>}`
- `{"v":1,"op":"dial","npub":<neighbour>,"port":<42100-42899>}` → the engine
  `connect`s to `127.0.0.1:<port>` at once (a runtime peer, never written to
  the YAML; gone when the node restarts, so the app dials again).

Limits: only the bridge port range, ≤16 distinct neighbours per node run, one
dial per npub per 2 s, 20 requests/s. Any app on the phone can ask; the node's
mesh npub is not secret, and Noise decides who a link is with.
