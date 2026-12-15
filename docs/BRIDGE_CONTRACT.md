# FIPS Node bridge: client contract

How another app on the same iPhone, iPad or Mac (for example Nostr Vault)
finds out whether FIPS Node is running, reads the node's identity, and turns
`<npub>.fips` into a mesh address. It is the iOS counterpart of
fips-android's `org.fips.client` `Status` and `Resolve` (fips-android
`rust/fips-host/src/share.rs`). The reply keys match Android's where the two
overlap, so one parser can read both.

Source: `app/Nearby/Sources/FipsNodeNearby/BridgeControl.swift`
(`BridgeControl.parse`, `BridgeSnapshot`, `MeshName`, `BridgeClient`). Tests:
`app/Nearby/Tests/FipsNodeNearbyTests/BridgeContractTests.swift`.

## Transport

- UDP to `127.0.0.1:4240`, on iPhone, iPad and Mac. The packet tunnel opens
  the socket once the node is up and closes it when the tunnel stops. Only
  loopback senders are answered.
- The Mac answers `status`, `resolve`, `listen` and `unlisten`. `hello`,
  `dial` and `linked` (the radio-hop ops) get no reply there, so no app on a
  Mac can make its node dial anything (`BridgeControlService(contractOnly:
  true)`). Mac `listen` has its own gate (see below).
- One JSON object per datagram, at most 512 bytes. Every request carries
  `"v":1`. Anything without `v: 1`, or with an unknown `op`, gets **no reply**.
- One request, one reply. Replies are at most 8192 bytes (macOS caps a
  loopback datagram at 9216), so read with a 9216-byte buffer.
- **No reply within about 1 s means FIPS Node is not running** (or its tunnel
  is off). That is the "is it installed and on" check: the app should fall
  back to its own path.

## Naming your app: `"app"` (optional)

Any request may carry `"app":"<your app's name or bundle id>"`, for example
`{"v":1,"op":"status","app":"Nostr Vault"}`. FIPS Node on iPhone and iPad
lists every app that has talked to the bridge on its Home, under "Apps using
this node", with when it was first and last seen (`BridgeAppLog`,
`BridgeAppBook` in `BridgeApps.swift`). A request without it shows as
"Unnamed app". It changes no reply. Control characters are dropped and at
most 64 characters kept. The node can't check the name, since any app can
reach 127.0.0.1, so Home says so. `BridgeClient(app:)` sends it for you.

## `status`: is the node up, and what is it

```json
{"v":1,"op":"status"}
```

Node running:

```json
{"v":1,"op":"status","ok":"status","running":true,
 "npub":"npub1…","address":"fd62:cb13:cbed:7cd5:417:c36a:9156:d19e",
 "mtu":1280,"dns_server":"fd00::53","uptime_s":93,
 "peers_total":1,
 "peers":[{"npub":"npub1…","node_addr":"17a8…","display_name":"pad",
           "connectivity":"direct","last_seen_ms":120,"authenticated_at_ms":1733800000000}]}
```

| Key | Meaning |
|---|---|
| `running` | The node is up. `false` comes with nothing else. |
| `npub` | The node's **mesh** key (never an account key). |
| `address` | The node's mesh address (`fd…`), the tunnel's own address. |
| `mtu` | Largest IPv6 packet the tunnel carries. |
| `dns_server` | The in-tunnel `.fips` resolver. Missing when names are switched off (`dns.enabled: false`). |
| `uptime_s` | Seconds since the node started. If it drops, the node restarted. |
| `peers` | Direct peers, trimmed to the fields above when the engine has them (also `srtt_ms`, `transport`, `transport_addr`). |
| `peers_total` | How many peers there are. If it is more than `peers.length`, the list was cut to fit one datagram. |
| `read_error` | Present when the peer list couldn't be read. That means "no peer feed", not "no peers". |

Node stopped (tunnel up, node not running yet): `{"v":1,"op":"status","ok":"status","running":false}`.

## `resolve`: `<npub>.fips` to a mesh address

```json
{"v":1,"op":"resolve","name":"npub1….fips"}
{"v":1,"op":"resolve","npub":"npub1…"}
```

`name` takes `<npub>.fips`, `<npub>.fips.` or a bare npub, case-insensitive.
`npub` is Android's request shape. Either works.

```json
{"v":1,"op":"resolve","ok":"resolved","npub":"npub1…","name":"npub1….fips",
 "addr":"fd17:a8f6:ef95:c1a9:b9e3:76b:bd43:44ff","registered":true}
```

- `addr` is `fd` followed by the first 15 bytes of SHA-256(the 32-byte x-only
  key), the same as upstream `FipsAddress::from_node_addr`. The test vector is
  the secp256k1 generator key, `npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d`
  → `fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2`, the value pinned in fips-core's
  identity tests. The npub's bech32 checksum is checked, so a mistyped npub
  is refused instead of being turned into a stranger's address.
- `registered` is `true` when the node already holds the key: the node
  itself or a direct peer, whose key came with the Noise handshake. The first
  packet to that address finds a route.
- When `registered` is `false`, the node can't map the address back to a
  key yet, and the first packet to a peer two or more hops away gets "no
  route". **Look up `<npub>.fips` through the system resolver once** (for
  example with `getaddrinfo`). The tunnel sends `.fips` queries to the node's
  own responder, which teaches it the key. This is the same
  resolve-then-register step Android's `Resolve` does inside the owner.
  The bridge doesn't do this step itself because the responder lives behind
  the tunnel's packet path, not on a socket the bridge can reach.

Bad name: `{"v":1,"op":"resolve","error":"invalid_input","message":"not a <npub>.fips name"}`
(Android's error shape).

## `.fips` names, and working out the address yourself

- Both tunnels answer `<npub>.fips` for the `fips` domain only (the Mac
  from this change). `status` carries `dns_server` when they
  do. The Mac turns `.fips` names on once for a saved config from the first
  Mac starter (`dns.enabled: false`); a user who turns them off keeps them off.
- An app doesn't need DNS to get the address: `addr` is a pure function of
  the npub (above), so Nostr Vault can compute `fd…` itself (the Swift client
  ships it as `MeshName.address(npub:)`). DNS (or a dial through the node)
  is still what *registers* a key two or more hops away, so with no
  `dns_server`, a first packet to an unregistered peer may get "no route"
  until the node has seen that key on the mesh.

## `listen` / `unlisten`: serve the mesh on a port (iPhone and iPad)

The way an app serves the mesh, the same as fips-android's `org.fips.client`
`listen(port)` / `unlisten(port)` (Android's `Listen` / `Unlisten`): the app
opens its port, and gates who it serves itself.

```json
{"v":1,"op":"listen","port":8080,"app":"Nostr Vault"}
{"v":1,"op":"listen","ok":"listening","port":8080}

{"v":1,"op":"unlisten","port":8080,"app":"Nostr Vault"}
{"v":1,"op":"unlisten","ok":"unlistened","port":8080}
```

- While a port is listened, the inbound filter (`rust/src/filter.rs`) lets a
  new TCP or UDP flow to it in from **any** mesh node, not only the peers in
  `inbound_from:`. Every other port keeps the `inbound_from:` rule. Pings,
  ICMPv6 and the rest are unchanged. **Anyone on the mesh can reach that port,
  so the app must check who connects** (for Nostr Vault: NIP-42 auth or its
  own allowlist). Bind the listener to the tunnel's address (`status`'s
  `address`) or `::` (on the Mac: the address only, below).
- Ports 1024–16383, as on Android (below Darwin's ephemeral range 49152–65535,
  which apps dial from), plus exactly port 80, Nostr Vault's mesh port (every
  NV build serves its vault on the mesh at :80). No other port below 1024.
  At most 8 per app and 32 on the node.
- Listening on a port you already hold answers `listening` again. Only the app
  that listened (the same `"app"` name) can unlisten; anyone else's `unlisten`
  answers `unlistened` and changes nothing, as on Android. The name isn't
  checked (any app can reach 127.0.0.1), so always send the same `"app"`.
- **Listens clear when the tunnel restarts.** The node and its filter start
  with none. When `status`'s `uptime_s` drops, the node restarted: listen
  again. Unlisten when the app stops serving. Nothing times a listen out.
- Errors, in Android's shape (`{"op":"listen","error":…,"message":…}`):
  `permission_denied` (port not 80 and not 1024–16383), `addr_in_use` (another app holds
  it), `out_of_memory` (too many listens), `not_connected` (no node running;
  nothing was opened), `invalid_input` (no port, or not 0–65535).
- `BridgeClient(app:).listen(_:)` and `.unlisten(_:)` send these, throwing
  `BridgeClient.Refused` with the error. Source: `BridgeListens`
  (`app/Nearby/Sources/FipsNodeNearby/BridgeListen.swift`); the tunnel hands
  the table to the filter with `FipsNodeSetListenPorts`
  (`rust/include/fipsnode.h`).
- **Mac (FIPS Node for Mac, build 11+): only a port you serve on the
  node's mesh address.** Any local process can reach 127.0.0.1:4240 and
  name any app, so the Mac bridge checks who holds the port
  (`MeshPortGate`, `app/Nearby/Sources/FipsNodeNearby/MeshPortGate.swift`):
  - a server on every IPv6 address (`[::]:port`, as AirPlay Receiver holds
    7000 and 5000) is refused with `permission_denied`;
  - your listener must be bound to the mesh address itself (`status`'s
    `address`, TCP or UDP) **before** you send `listen`; binding `::` does
    not count on the Mac. Otherwise `permission_denied`, "nothing serves
    port …";
  - the Mac checks again every 2 s and closes the port when your socket is
    gone or a server on every address appears: listen again after you
    re-bind;
  - a server on `[::1]:port` (loopback only) also blocks that port.

## `stream`: reach `npub:port` over the mesh (iPhone and iPad)

Upstream's model: the far side binds a fixed port and checks the caller's
npub itself. On a phone, dialing the fd address through the system works
too, but the kernel picks the route, and a LAN ULA, a rogue Router
Advertisement or another VPN can win it (FIPS VNC audit S3). `stream` keeps
the connection inside the node: it ends the mesh TCP itself and hands the app
a one-use loopback port.

```
app  -> {"v":1,"op":"stream","npub":"npub1…","port":5900,"app":"FIPS VNC"}
node <- {"v":1,"op":"stream","ok":"stream","npub":"npub1…","port":5900,
         "local":41234,"token":"<32 hex>","proof":"<32 hex>"}
```

- Connect to `127.0.0.1:<local>` within 10 s and send `<token>\n` as the
  first line, nothing after it. The node answers `<proof>\n`; check it
  before sending anything else (it proves this is the node's port).
- A wrong or missing token closes that connection only; the port keeps
  waiting, up to 8 bad tries. So a local app racing to the port gets nothing
  and the real app still gets its stream. The token is not authorization:
  any app can ask for its own stream. The far side's npub check is.
- The far side sees this node's npub. Up to 8 streams open or waiting at once.
- Errors: `invalid_name` (npub), `invalid_input` (port), `not_connected`,
  `refused` (too many streams, own address), `unsupported` (the Mac bridge).

## Letting another device in: `fipsnode://trust` (iPhone and iPad)

The inbound filter drops every new flow unless its source is a peer the user
added (`rust/src/filter.rs`), or it goes to a port an app listens on (above).
For an app that serves the mesh, `listen` is the way, and `fipsnode://trust`
is kept but not used by Nostr Vault for now. The bridge can't add one: it isn't
authenticated, so any app could add itself. Instead an app opens:

```
fipsnode://trust?npub=<the other device's FIPS node npub>&name=iPad&from=Nostr%20Vault
```

FIPS Node opens on a sheet: "Nostr Vault wants your device 'iPad' to reach
this phone. Allow?" (`app-common/TrustLink.swift`, `TrustSheet.swift`, both apps).

- **Allow** adds the npub to `peers:` (named `name`, `via_nostr: true`,
  `auto_connect`), and the tunnel restarts with it in `inbound_from:` too.
  Nothing is ever added without that tap.
- An npub already in `peers:` shows "Already allowed" and its entry is left
  as the user set it. FIPS Node's own key, the public nodes it ships, a bad
  checksum, or more than 32 trusted devices are refused with a reason.
- `name` and `from` are shown as the link says (cleaned of control and
  direction characters, at most 40 characters), and the sheet says FIPS Node
  can't check which app sent it. Allow is live only after 0.8 s, and a second
  link while a sheet is up is ignored.
- Nothing comes back to the calling app. To see the result, ask `status`
  after the user returns: the device's npub shows in `peers` once linked.
- **Mac: not yet.** No `fipsnode://trust` sheet on the Mac: a phone reaches
  the Mac from its QR (Link your iPhone), or a peer is added under Peers.

## Cost and limits

`status` and `resolve` both read from one snapshot (status JSON plus
`show_peers`), taken at most once a second on the bridge's single engine
queue, the same rule as `hello`. A flood of requests never costs more than
one engine read a second. A request that arrives before the first snapshot
waits for it (up to 8 waiting). After that, everything is answered from the
snapshot. The bridge's other ops (`hello`, `dial`, `linked`) are for apps
that carry a radio hop and are described at the top of `BridgeControl.swift`.

## Swift client

`BridgeClient` in the `FipsNodeNearby` package. It blocks, so call it off the main thread.

```swift
let fips = BridgeClient(app: "Nostr Vault") // 127.0.0.1:4240, 1 s timeout; app is optional
if let st = try? fips.status(), st.running {
    // FIPS Node is on: use st.npub / st.address, route over the tunnel.
    let r = try fips.resolve("\(npub).fips")
    if !r.registered { _ = try? await resolveSystemDNS("\(npub).fips") }
    connect(to: r.addr)
} else {
    // Not installed, tunnel off, or node down: use the app's own fips.
}
```

## What it is not

- Not a packet pipe. iOS has no cross-app IPC to a tunnel, and none is
  needed: the tunnel already carries every app's traffic to `fd…` and
  `<npub>.fips` with ordinary sockets. That is why Android's `attach` and
  `listen` have no iOS counterpart.
- Not authenticated. Any app on the device can ask. The answers are public
  facts (the node's mesh npub and address, its direct peers' mesh npubs),
  and `dial` stays behind its own limits.
