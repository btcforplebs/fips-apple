# FipsRadioLanes: Bluetooth LE lane

Off by default (Advanced > Bluetooth). When it's on, this node links to FIPS
phones in Bluetooth range with no internet. It speaks the FIPS BLE wire that
upstream FIPS and Myco's Android `BleRadio` use. Design: Option R in our BLE design notes (not public yet).

## How it runs

- **The radio runs in the app, not the packet tunnel.** On 12-09 we measured
  that radios inside the tunnel can find peers but carry no data. CoreBluetooth
  background modes are for apps only.
- **Each peer gets a `RadioRelay`** on `[::1]:<42100-42899>`. The app asks the
  tunnel's bridge port (`127.0.0.1:4240`) to dial it:
  `{"op":"dial","lane":"radio",…}`. The node then dials it from its `radio` UDP
  instance (`udp/radio`). The tunnel adds that instance to the YAML at start
  (`Shared/RadioTransportYAML.swift`):
  - `[::]:0` (dual-stack on Darwin), MTU 1400, `accept_connections: false`: the node only dials relays; strangers get no link.
  - Numeric IPv4 peers such as the droplet pick `main` by family.
  - The engine refuses a loopback-bound instance whenever a peer has an
    internet address, which is why it can't be `[::1]`.
- **`PeerSession` speaks the L2CAP wire:**
  - `[0x00][32-byte pubkey]` each way, 5 s timeout.
  - Then FMP packets are split by their own length (`FMPDeframer`) and sent
    one datagram each.
- **`LinkBook`:** at most 4 links and one per peer key. When both sides dial,
  upstream's rule decides: the outbound link of the side with the smaller
  node address survives.

## What goes on air

- The FIPS service UUID `9C90B790-…`.
- The L2CAP PSM on a readable GATT characteristic `ABDD3056-…` (2 bytes LE).
  iOS can't put Service Data in an advert.
- No name, key or address in the advert. But any phone that opens the PSM
  gets the node's public MESH npub in the exchange, over an unencrypted
  channel (the Myco wire is built that way), so the npub works as a stable
  tag while the lane is on. Never the account key; this package never sees a
  secret key.
- A claimed key is believed only after the node confirms it (bridge
  `linked`: the npub is an authenticated peer whose link runs through this
  relay) within 15 s, or the session closes. A confirmed session is never
  evicted by a newcomer; liveness is re-checked every 30 s.

## Directions

| | Works |
|---|---|
| iPhone dials Android (Myco / sits-android) | yes: PSM from Service Data 0x9C90 |
| Android dials iPhone | **no**, until Android reads the GATT PSM characteristic (Tal's fallback) |
| iPhone ↔ iPhone | yes: the dialer reads the GATT characteristic |
| App in background | our dialing keeps working. Our advert goes to the overflow area, so others can't find us |

## Tests

- `swift test`: the npub codec, PSM, exchange, FMP splitting, sessions, link
  rules and the `[::1]` relay. No radio and no Rust build needed.
- The tunnel half on real nodes: `rust/tests/radio_lane.rs`.
- The injected YAML passes the engine's own validation:
  `AppTests/RadioTransportYAMLTests.swift`.
