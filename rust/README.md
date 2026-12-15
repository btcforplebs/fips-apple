# fipsnode

A whole FIPS node as a static library, built for an iOS packet tunnel (the
"FIPS Node (beta)" app). The tunnel owns the TUN; this library is the node.

- **Start / stop** from a YAML string (the node config) and a mesh key.
- **Packets** go in with `FipsNodeSendPacket` and come out of a C callback.
- **Status** as JSON, never blocking (fine on the main thread).
- **Control pass-through**: the node's read-only `show_*` queries and `connect`.
- **Network changes**: `FipsNodeNetworkChanged` pokes the node's path check
  (call it from `NWPathMonitor`).
- **Log lines** go to a second C callback, because an extension has no terminal.
- **`.fips` names**: `http://<npub>.fips/` opens in Safari and other apps
  while the tunnel is up. See "`.fips` names" below.

The C API is `include/fipsnode.h`, and each call is described there.

## Keys

The mesh key is the node's own. The app generates or imports it, and it is
**never a Nostr account key**. It is passed beside the config and never inside
it: a config with `node.identity.nsec` is refused. `FipsNodeNpub` and
`FipsNodeAddress` give the npub and the `fd…` tunnel address for a key
without starting anything.

## What it changes in your config

As little as it can:

- `node.control.enabled` is forced off. The control socket binds a unix
  socket the extension's sandbox cannot write, so the node would not start.
  Use `FipsNodeControl` instead.
- No system TUN is created, whatever `tun.*` says. The tunnel is the TUN.
- `dns.port` is 0 (any free port) unless the YAML names one. Only this
  library talks to the engine's responder, and the engine's fixed default
  (5354) is one port for the whole phone.

Everything else (peers, transports, Nostr rendezvous, leaf-only, limits, DNS)
is used exactly as written. `FipsNodeValidateConfig` runs the same checks as
start, so the settings screen can reject a bad config before it saves it.

## Packet tunnel wiring (Swift sketch)

```swift
// Tunnel settings: address = FipsNodeAddress(nsec), prefix 128,
// route fd00::/8, MTU = status "mtu" (1280 or more).
FipsNodeStart(nsec, yaml, { ctx, pkt, len in
    let tunnel = Unmanaged<PacketTunnelProvider>.fromOpaque(ctx!).takeUnretainedValue()
    tunnel.packetFlow.writePackets([Data(bytes: pkt!, count: len)], withProtocols: [AF_INET6 as NSNumber])
}, Unmanaged.passUnretained(self).toOpaque(), &err)

func readLoop() {
    packetFlow.readPackets { packets, _ in
        for p in packets { p.withUnsafeBytes { _ = FipsNodeSendPacket($0.baseAddress, p.count) } }
        self.readLoop()
    }
}
```

`FipsNodeStart` blocks for up to about 30 s, so call it off the main thread.
`FipsNodeStop` waits for the node, and no callback runs after it returns.

## `.fips` names

The tunnel gives iOS one DNS server, for the domain `fips` only:

```swift
// After FipsNodeStart, with the status JSON in `st`:
if let server = st["dns_server"] as? String {       // "fd00::53"; absent when dns is off
    let dns = NEDNSSettings(servers: [server])
    dns.matchDomains = ["fips"]                     // only .fips names come here
    dns.matchDomainsNoSearch = true                 // and "fips" is not a search domain
    settings.dnsSettings = dns
}
```

That is the whole hook. `fd00::53` is inside the tunnel's `fd00::/8` route,
so a `.fips` lookup from any app arrives in `FipsNodeSendPacket` like every
other packet. `src/dns.rs` lifts it out (it never enters the mesh), asks the
engine's own `.fips` responder on loopback, and writes the answer back on
the packet callback. Going through the engine's responder is upstream's way
for an app-owned TUN (`Node::dns_local_addr`), and it is what teaches the
node the key behind the name: without that, the first packet to the
address gets "no route".

- `<npub>.fips` gets its AAAA (the npub's `fd…` address). An A query for it
  gets an empty answer. Every other name, under `fips` or not, gets NXDOMAIN.
- A `.fips` name never goes to real DNS while the tunnel is up: iOS sends
  names under a match domain to that domain's server only, and this library
  sends a query nowhere but the responder on loopback (`dns::dial_addr`
  refuses any other address). With `dns.enabled: false`, or a responder
  that does not answer, the phone gets SERVFAIL at once.
- With the tunnel off, iOS asks its normal DNS for a `.fips` name, as it
  does for any name. Nothing in this library runs then.
- The config needs `dns.enabled: true` (the engine's default).

## Build

```sh
engine/fetch.sh         # first: the engine into engine/src (our fork's combined branch)
./build_ios.sh          # device + simulator slices, plus build/ios/FipsNode.xcframework
./build_ios.sh device   # aarch64-apple-ios only
cargo test              # the tests run real nodes over loopback UDP on the Mac
```

The device slice is about 150 MB as an archive. A test C program that
links it for iOS 17 arm64 comes out at 27 MB, and it needs no extra
frameworks or `-l` flags.

The Rust toolchain is pinned in `rust-toolchain.toml` (1.94.1).

## The engine: upstream master plus our PR branches

The engine is **btcforplebs/fips `combined` at
`592c4f5598f9b836d54d66cba209925f6fd8884b`**, which `engine/PIN` records.
`combined` is upstream jmcorgan/fips master
(`b3f89101f18eb8beeb3b25706df83231d5b9df72`, 2026-12-14, 0.6.0-dev) with each of our upstream PR branches
merged in, so the app builds the exact code we have offered upstream and
nothing else. `tests/lock.rs` fails if engine/src is not exactly PIN, or if
this README names a different commit.

| Branch on btcforplebs/fips | Upstream PR | What | Why the node app needs it |
|---|---|---|---|
| `master-ios-app-owned-tun-pr` | #221 | iOS as an embedded build target: `ipv6tun/tun.rs` gives iOS Android's app-owned TUN stubs, plus an `ios-check` CI job and an iOS row in the README | Upstream master does not build for `aarch64-apple-ios` without it |
| `master-embedded-control-pr` | #222 | `Node::enable_embedded_control()`: an in-process control handle | An extension cannot bind the control socket; `show_*` and `connect` go through this |

Each branch sits directly on upstream master; none needs another. Nothing
else is in `combined`: the engine runs upstream's protocol unmodified, and
these two only make it build for iOS and answer control in-process. #222 is
ready for review (Logen, 12-09); #221 stays a draft until he says otherwise.
#223 (two Linux-only test imports) landed upstream as 6e44e88b7 on 2026-12-10,
so its branch left `combined`.
`master-link-dead-heartbeat-floor` (link-dead floored at twice the heartbeat,
not a fixed 30 s) left `combined` on 2026-12-12 (Logen: upstream's protocol,
no modified pieces), so the phone's 12 s link-dead runs at upstream's 30 s.
The DNS override is not an engine change and is not on main: it lives on
the `dns-fork` branch of this repo (`src/dns.rs` there, and the apps).

To follow upstream master (daily): in a btcforplebs/fips checkout, rebase
each branch above on the new upstream master and force-push it, then rebuild
`combined` as upstream master plus `git merge --no-ff` of each branch, force-
push it, and push a `combined-YYYY-MM-DD` tag on it so the old PIN stays
fetchable. Then `engine/fetch.sh --bump`, `cargo test` and `./build_ios.sh`;
commit `engine/PIN` and the new sha here only when all of them pass. When
upstream merges one of the PRs, drop its branch from `combined`.

Before this, the engine was upstream plus two patch files in
`engine/patches/` (0001 = the TUN half of #221, 0002 = #222); they are gone.

These Nostr Vault patches (`btcforplebs/fips` nv/master `22897aa7`) are
**not** carried:

- **D, native datagram API half**: this is for NV's browser relay. A packet
  tunnel node does not use it.
- **B, `add_peer` / `cache_identity` / runtime peer list**: NV adds note
  authors' Vaults at run time. The node app changes peers through the YAML.
- **A, `leaf_only` transit block, and its static-leaf suite**: upstream's
  `leaf_only` shapes only the bloom filter (our issue #216 is unanswered).
  The node app runs whatever upstream's leaf-only does.
- **C, `auto_reconnect: false` honours `max_retries`**: upstream fixed this
  (#212, d59122aa).
- **F, `reserved_npubs`**: NV's own-device session slots. The node app has
  no own-devices list.
- **H, lookup asks the tree parent after a refused filter (2 commits)**:
  this is a routing fix, not something an embedder needs. It belongs
  upstream on its own.
- **J, `local_candidate_ips`**: upstream offers `share_local_candidates`.
  #215 is still open. Bring J back if punch offers from a phone with the
  tunnel up turn out to advertise the wrong addresses.

## Tests

- `src/config.rs`: a key in the YAML is refused, control is forced off, a bad
  config is an error and never a silent default, and user settings survive.
- `tests/two_nodes.rs`: two real nodes on loopback. A packet sent into A comes
  out of B's callback and the reply comes back; `show_peers` sees the peer;
  commands outside the list are refused; non-IPv6 input is refused; an
  unknown destination gets an ICMPv6 answer; a restart keeps the npub.
- `src/dns.rs`: which packets are queries for the resolver, the reply
  packet and its checksum, SERVFAIL, loopback only, and no callback after
  the resolver stops.
- `tests/dns.rs`: one real node. An npub name gets its address and the node
  learns the key; every other name is NXDOMAIN; with DNS off the answer is
  SERVFAIL; no query enters the mesh.
- `tests/c_abi.rs`: the C ABI end to end, with its codes, strings and
  idempotent stop.
- `tests/header.rs`: the header and `c_api.rs` declare the same functions
  and codes.

## Where it came from

It is cut down from Nostr Vault's `fips-v2-android` (`node.rs`, `c_api.rs`,
`build_fips_ios.sh`). These parts were removed: the smoltcp TCP stack,
ingress and export, the strangers' door, the browser relay link, Nearby, and
the BLE radio. The plan is in `RESEARCH/NV_FIPS_060_MOVE_OUT_PLAN_2026_12_08.md`
§4-5 in the Buzz workspace. The engine moved from NV's pin to upstream master in S1b (2026-12-08).

## Not done here

- `.fips` names are tested on the Mac only. Whether Safari on a phone
  resolves them through the match domain (and with iCloud Private Relay or
  a DNS profile on) is a device check.
- Nothing has run on a device yet. Memory use inside a packet tunnel is S0's
  question (Ted).
