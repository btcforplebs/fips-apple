//! `fipsnode`: one whole FIPS node for an iOS packet tunnel.
//!
//! The tunnel owns the TUN. Packets the node has for the phone come out of a
//! callback ([`PacketSink`]); packets the phone sends go in with
//! [`FipsNode::send_packet`]. The node is configured by a YAML string (the
//! app's settings) and runs as a mesh key passed beside it, never in it. The
//! mesh key is the node's own and is never a Nostr account key.
//!
//! The Rust API ([`FipsNode`]) is a handle, so tests can run two nodes in one
//! process. The C API (`include/fipsnode.h`, [`c_api`]) keeps one node per
//! process, which is what an extension has.

mod node;
pub mod config;
pub mod dns;
pub mod filter;
pub mod c_api;
mod logging;
pub mod stream;

use std::net::Ipv6Addr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use fips::Identity;
use fips::fips_core::identity::{decode_nsec, encode_nsec};
use serde::Serialize;

pub use logging::{LogSink, set_log_sink};

/// Where the node's packets for the phone go: one IPv6 packet per call, on
/// the node's pump thread or its `.fips` resolver, never two at once. It must not block for long: while it runs, the
/// node's queue to the app fills and the node drops (and counts) packets.
pub type PacketSink = Box<dyn Fn(&[u8]) + Send + 'static>;

/// The TCP MSS ceiling for SYN-flagged segments both ways: the same as
/// fips-android's (`tun.rs`). The engine clamps nothing on an app-owned TUN
/// path but a SYN it held for a handshake (`Node::enable_app_owned_tun`), and
/// asks the embedder to clamp both directions.
pub const MAX_MSS: u16 = 1220;

/// Clamp a TCP SYN or SYN-ACK's MSS option to [`MAX_MSS`] (only ever lowers;
/// fixes the checksum). True when it changed the packet.
pub fn clamp_mss(packet: &mut [u8]) -> bool {
    fips::ipv6tun::tcp_mss::clamp_tcp_mss(packet, MAX_MSS)
}

/// A packet from the phone on its way into the mesh: MSS clamped, and its
/// flow tracked before the send, so a reply (or the node's own ICMPv6 error
/// about it) is let back in even if this one is then dropped.
fn prepare_outbound(firewall: &filter::Firewall, pkt: &[u8]) -> Vec<u8> {
    let mut pkt = pkt.to_vec();
    clamp_mss(&mut pkt);
    firewall.note_outbound(&pkt);
    pkt
}

/// One packet into the mesh, through the outbound filter (the phone's
/// packets and the stream engine's alike).
fn into_mesh(to_mesh: &fips::ipv6tun::tun::TunOutboundTx, firewall: &filter::Firewall, counters: &Counters, pkt: &[u8]) -> Result<(), SendError> {
    let pkt = prepare_outbound(firewall, pkt);
    let len = pkt.len() as u64;
    match to_mesh.try_send(pkt) {
        Ok(()) => {
            counters.to_mesh.fetch_add(1, Ordering::Relaxed);
            counters.to_mesh_bytes.fetch_add(len, Ordering::Relaxed);
            Ok(())
        }
        Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {
            counters.to_mesh_dropped.fetch_add(1, Ordering::Relaxed);
            Err(SendError::Full)
        }
        Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => Err(SendError::Stopped),
    }
}

/// A packet from the mesh for the phone: false when the inbound filter drops
/// it, else MSS clamped and ready to hand over.
fn admit_inbound(firewall: &filter::Firewall, pkt: &mut [u8]) -> bool {
    if !firewall.allow_inbound(pkt) {
        return false;
    }
    clamp_mss(pkt);
    true
}

/// The mesh addresses that may open flows to the phone, for
/// [`filter::Firewall`]: the `inbound_from` npubs that are also in the
/// config's `peers:` (a stale list can't trust a node the user removed). An
/// npub that does not decode is left out.
pub fn inbound_addresses(config: &fips::Config, inbound_from: &[String]) -> Vec<Ipv6Addr> {
    let decode = |n: &str| fips::fips_core::identity::PeerIdentity::from_npub(n.trim()).ok().map(|id| id.address().to_ipv6());
    let peers: std::collections::HashSet<Ipv6Addr> = config.peers.iter().filter_map(|p| decode(&p.npub)).collect();
    inbound_from.iter().filter_map(|n| decode(n)).filter(|a| peers.contains(a)).collect()
}

/// How long the pump waits for a packet before it looks at its stop flag.
const PUMP_POLL: Duration = Duration::from_millis(200);

/// Control requests the app may make. Reads (`show_*`) answer from the
/// node's snapshots; `connect` dials a peer at an address. Anything that
/// changes the node's standing config (`add_peer`, `cache_identity`, ...)
/// is not passed through: the app changes the YAML and restarts.
pub fn control_allowed(command: &str) -> bool {
    (command.starts_with("show_") && command.len() > "show_".len()
        && command.bytes().all(|b| b.is_ascii_lowercase() || b == b'_'))
        || command == "connect"
}

/// The longest a control request may wait.
pub const MAX_CONTROL_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, PartialEq, Eq)]
pub enum SendError {
    /// Not an IPv6 packet (too short, or the version nibble is not 6).
    NotIpv6,
    /// The node's inbound queue is full; the packet was dropped.
    Full,
    /// The node has stopped.
    Stopped,
}

#[derive(Default)]
struct Counters {
    to_mesh: AtomicU64,
    to_mesh_bytes: AtomicU64,
    to_mesh_dropped: AtomicU64,
    to_mesh_rejected: AtomicU64,
    from_mesh: AtomicU64,
    from_mesh_bytes: AtomicU64,
    from_mesh_filtered: AtomicU64,
}

/// What [`FipsNode::status`] reports, serialised as the status JSON.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Status {
    pub running: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub npub: Option<String>,
    /// The node's mesh address (`fd…`), the tunnel's own address.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    /// The largest IPv6 packet the node carries: the tunnel's MTU.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mtu: Option<usize>,
    /// The in-tunnel resolver for `.fips` names ([`dns::RESOLVER`]), present
    /// only while names resolve: the tunnel's DNS server for the match
    /// domain `fips`. Absent with `dns.enabled: false`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dns_server: Option<String>,
    pub uptime_s: u64,
    /// Packets from the phone into the mesh, and their bytes.
    pub packets_to_mesh: u64,
    pub bytes_to_mesh: u64,
    /// Dropped because the node's queue was full.
    pub dropped_to_mesh: u64,
    /// Refused because they were not IPv6.
    pub rejected_to_mesh: u64,
    /// Packets from the mesh handed to the phone, and their bytes.
    pub packets_from_mesh: u64,
    pub bytes_from_mesh: u64,
    /// Dropped by the inbound filter ([`filter`]): new flows from nodes not
    /// in `peers:`, and anything it can't read.
    pub filtered_from_mesh: u64,
}

impl Status {
    pub fn stopped() -> Self {
        Self {
            running: false,
            npub: None,
            address: None,
            mtu: None,
            dns_server: None,
            uptime_s: 0,
            packets_to_mesh: 0,
            bytes_to_mesh: 0,
            dropped_to_mesh: 0,
            rejected_to_mesh: 0,
            packets_from_mesh: 0,
            bytes_from_mesh: 0,
            filtered_from_mesh: 0,
        }
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| "{\"running\":false}".into())
    }
}

/// A running node. Dropping it stops it.
pub struct FipsNode {
    npub: String,
    address: Ipv6Addr,
    mtu: usize,
    /// Before the node's threads, so it stops first (see `shutdown`).
    resolver: Option<dns::Resolver>,
    dns_serving: bool,
    /// The engine's `.fips` responder, asked directly by [`FipsNode::stream`].
    responder: Option<std::net::SocketAddr>,
    /// One-use local ports spliced to `npub:port` (src/stream.rs).
    streams: Arc<stream::Streams>,
    started: Instant,
    to_mesh: fips::ipv6tun::tun::TunOutboundTx,
    control: node::NodeControl,
    netmon: fips::NetmonTrigger,
    counters: Arc<Counters>,
    firewall: Arc<filter::Firewall>,
    pump_stop: Arc<AtomicBool>,
    pump: Option<std::thread::JoinHandle<()>>,
    stop: Option<tokio::sync::oneshot::Sender<()>>,
    node_thread: Option<std::thread::JoinHandle<()>>,
}

/// A fresh mesh key, as an nsec. Only ever a mesh key: never use it, or
/// accept one, as a Nostr account key.
pub fn generate_nsec() -> String {
    encode_nsec(&Identity::generate().keypair().secret_key())
}

/// The npub a mesh key runs as.
pub fn npub_of(nsec: &str) -> Result<String> {
    Ok(Identity::from_secret_key(decode_nsec(nsec.trim()).context("not a valid nsec")?).npub())
}

/// The node's mesh address for a key, without starting it (the tunnel's
/// address is set before the node is up).
pub fn address_of(nsec: &str) -> Result<Ipv6Addr> {
    Ok(Identity::from_secret_key(decode_nsec(nsec.trim()).context("not a valid nsec")?).address().to_ipv6())
}

impl FipsNode {
    /// Start a node as `nsec` with the config `yaml` (see [`config::parse`]).
    /// Returns once the node is up, or after at most 30 s with an error.
    pub fn start(nsec: &str, yaml: &str, sink: PacketSink) -> Result<Self> {
        let identity = Identity::from_secret_key(decode_nsec(nsec.trim()).context("not a valid nsec")?);
        let (config, inbound_from) = config::parse_with_inbound(yaml)?;
        let firewall = Arc::new(filter::Firewall::new());
        firewall.set_allowed_peers(inbound_addresses(&config, &inbound_from));
        let node::Spawned { npub, address, mtu, dns: responder, tun, control, netmon, stop, thread } =
            node::spawn(identity, config, "fipsnode")?;
        let (to_mesh, from_mesh) = tun;
        let counters = Arc::new(Counters::default());
        let pump_stop = Arc::new(AtomicBool::new(false));
        let sink: dns::SharedSink = Arc::new(std::sync::Mutex::new(sink));
        let streams = {
            let (to_mesh, firewall, counters) = (to_mesh.clone(), firewall.clone(), counters.clone());
            // A full queue never stalls the stream thread: it keeps the packet
            // and sends nothing new until the queue takes it (src/stream.rs). The
            // capacity check keeps most held packets out of `to_mesh_dropped`;
            // one that races the tun path for the last slot is still counted.
            let out: stream::ToMesh = Arc::new(move |p: &[u8]| {
                if to_mesh.capacity() == 0 {
                    return false;
                }
                !matches!(into_mesh(&to_mesh, &firewall, &counters, p), Err(SendError::Full))
            });
            match stream::Streams::start(address, mtu, out) {
                Ok(s) => s,
                Err(e) => {
                    let _ = stop.send(());
                    let _ = thread.join();
                    return Err(e.into());
                }
            }
        };
        let pump = {
            let sink = sink.clone();
            let streams = streams.clone();
            let counters = counters.clone();
            let firewall = firewall.clone();
            let pump_stop = pump_stop.clone();
            std::thread::Builder::new().name("fipsnode-pump".into()).spawn(move || {
                while !pump_stop.load(Ordering::Relaxed) {
                    match from_mesh.recv_timeout(PUMP_POLL) {
                        Ok(mut pkt) => {
                            if !admit_inbound(&firewall, &mut pkt) {
                                counters.from_mesh_filtered.fetch_add(1, Ordering::Relaxed);
                                continue;
                            }
                            // A stream's own TCP never reaches the phone's stack.
                            if streams.take(&pkt) {
                                continue;
                            }
                            counters.from_mesh.fetch_add(1, Ordering::Relaxed);
                            counters.from_mesh_bytes.fetch_add(pkt.len() as u64, Ordering::Relaxed);
                            dns::deliver(&sink, &pkt);
                        }
                        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
                        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                    }
                }
            })
        };
        let pump = match pump {
            Ok(p) => p,
            Err(e) => {
                streams.stop();
                let _ = stop.send(());
                let _ = thread.join();
                return Err(e.into());
            }
        };
        // `.fips` names: queries the phone sends to the in-tunnel resolver
        // are answered here and never enter the mesh (src/dns.rs).
        let dns_serving = dns::Resolver::serving(responder);
        let resolver = match dns::Resolver::start(address, responder, sink) {
            Ok(r) => Some(r),
            Err(e) => {
                tracing::warn!("the .fips resolver did not start: {e}");
                None
            }
        };
        let dns_serving = dns_serving && resolver.is_some();
        tracing::info!(%npub, %address, mtu, dns = dns_serving, "fipsnode started");
        Ok(Self {
            npub,
            address,
            mtu,
            resolver,
            dns_serving,
            responder,
            streams,
            started: Instant::now(),
            to_mesh,
            control,
            netmon,
            counters,
            firewall,
            pump_stop,
            pump: Some(pump),
            stop: Some(stop),
            node_thread: Some(thread),
        })
    }

    pub fn npub(&self) -> &str {
        &self.npub
    }

    pub fn address(&self) -> Ipv6Addr {
        self.address
    }

    pub fn mtu(&self) -> usize {
        self.mtu
    }

    /// Hand one IPv6 packet from the phone to the node. Never blocks: a full
    /// queue drops the packet (TCP resends; this is what a TUN does too).
    pub fn send_packet(&self, pkt: &[u8]) -> Result<(), SendError> {
        if pkt.len() < 40 || pkt[0] >> 4 != 6 {
            self.counters.to_mesh_rejected.fetch_add(1, Ordering::Relaxed);
            return Err(SendError::NotIpv6);
        }
        if self.resolver.as_ref().is_some_and(|r| r.take(pkt)) {
            return Ok(());
        }
        self.into_mesh(pkt)
    }

    /// One packet into the mesh, through the outbound filter.
    fn into_mesh(&self, pkt: &[u8]) -> Result<(), SendError> {
        into_mesh(&self.to_mesh, &self.firewall, &self.counters, pkt)
    }

    /// A one-use 127.0.0.1 port spliced to `npub:port` over the mesh, behind a
    /// strict token (src/stream.rs). The far side checks this node's npub
    /// itself, the upstream way; nothing is opened inbound here.
    pub fn stream(&self, npub: &str, port: u16) -> Result<stream::Offer> {
        let n = npub.trim().trim_end_matches('.').trim_end_matches(".fips");
        let peer = fips::fips_core::identity::PeerIdentity::from_npub(n)
            .map_err(|e| anyhow::anyhow!("not a valid npub: {e}"))?
            .address()
            .to_ipv6();
        anyhow::ensure!(port != 0, "port 0");
        // Teach the node the far key first (a node two hops away is
        // otherwise "no route"): one AAAA question to the engine's responder.
        if let Some(addr) = self.responder.and_then(dns::dial_addr) {
            dns::learn(addr, &format!("{n}.fips"));
        }
        Ok(self.streams.offer(peer, port)?)
    }

    /// Stream counters for `status`.
    pub fn stream_counters(&self) -> &stream::Counters {
        &self.streams.counters
    }

    /// The ports apps listen on through the bridge (`listen`): new TCP and
    /// UDP flows to them pass the inbound filter from any mesh source.
    /// Replaces the earlier set; a node starts with none.
    pub fn set_listen_ports(&self, ports: &[u16]) {
        self.firewall.set_listen_ports(ports.iter().copied());
        tracing::info!(ports = ?self.firewall.listen_ports(), "inbound filter: listen ports set");
    }

    /// Tell the node the network changed (Wi-Fi ↔ cellular, a new address),
    /// so it re-checks its paths now instead of at its next poll. Cheap and
    /// safe from any thread; wire it to `NWPathMonitor`'s path updates.
    pub fn network_changed(&self) {
        self.netmon.poke();
    }

    /// Ask the node: one of [`control_allowed`]'s commands, its params as a
    /// JSON object (or null). The answer's data, or the node's error message.
    pub fn control(&self, command: &str, params: serde_json::Value, timeout: Duration) -> Result<serde_json::Value> {
        anyhow::ensure!(control_allowed(command), "control command {command:?} is not allowed");
        let params = match params {
            serde_json::Value::Null => serde_json::json!({}),
            p @ serde_json::Value::Object(_) => p,
            _ => anyhow::bail!("control params must be a JSON object"),
        };
        let timeout = timeout.min(MAX_CONTROL_TIMEOUT);
        Ok(self.control.request(command, params, timeout)?.unwrap_or(serde_json::Value::Null))
    }

    pub fn status(&self) -> Status {
        let c = &self.counters;
        let get = |a: &AtomicU64| a.load(Ordering::Relaxed);
        Status {
            running: true,
            npub: Some(self.npub.clone()),
            address: Some(self.address.to_string()),
            mtu: Some(self.mtu),
            dns_server: self.dns_serving.then(|| dns::RESOLVER.to_string()),
            uptime_s: self.started.elapsed().as_secs(),
            packets_to_mesh: get(&c.to_mesh),
            bytes_to_mesh: get(&c.to_mesh_bytes),
            dropped_to_mesh: get(&c.to_mesh_dropped),
            rejected_to_mesh: get(&c.to_mesh_rejected),
            packets_from_mesh: get(&c.from_mesh),
            bytes_from_mesh: get(&c.from_mesh_bytes),
            filtered_from_mesh: get(&c.from_mesh_filtered),
        }
    }

    /// Stop the node and wait for its threads. Same as dropping it.
    pub fn stop(self) {}

    fn shutdown(&mut self) {
        // First: it waits for its worker, so no answer is delivered later.
        self.resolver.take();
        self.streams.stop();
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
        if let Some(t) = self.node_thread.take() {
            let _ = t.join();
        }
        // After the node, so the pump drains what the node left and then
        // sees the channel close; the flag covers a node that never closes it.
        self.pump_stop.store(true, Ordering::Relaxed);
        if let Some(p) = self.pump.take() {
            let _ = p.join();
        }
        tracing::info!(npub = %self.npub, "fipsnode stopped");
    }
}

impl Drop for FipsNode {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allowlist() {
        for ok in ["show_status", "show_peers", "show_sessions", "show_tree", "show_transports", "connect"] {
            assert!(control_allowed(ok), "{ok}");
        }
        for no in ["add_peer", "cache_identity", "disconnect", "show_", "show_Peers", "show_x;rm", "", "connect "] {
            assert!(!control_allowed(no), "{no:?}");
        }
    }

    #[test]
    fn key_helpers_agree() {
        let nsec = generate_nsec();
        assert!(nsec.starts_with("nsec1"));
        let npub = npub_of(&nsec).unwrap();
        assert!(npub.starts_with("npub1"));
        assert_ne!(npub_of(&generate_nsec()).unwrap(), npub, "two keys, one npub");
        let addr = address_of(&nsec).unwrap();
        assert_eq!(addr.octets()[0], 0xfd, "mesh addresses are fd00::/8: {addr}");
        assert_eq!(npub_of(&format!("  {nsec}\n")).unwrap(), npub, "whitespace from a paste");
        assert!(npub_of("nsec1notakey").is_err());
        assert!(npub_of(&npub).is_err(), "an npub is not a key");
    }

    fn syn(src: Ipv6Addr, sport: u16, dst: Ipv6Addr, dport: u16, flags: u8, mss: u16) -> Vec<u8> {
        // IPv6 + 24-byte TCP header with one MSS option.
        let mut p = vec![0u8; 64];
        p[0] = 0x60;
        p[4..6].copy_from_slice(&24u16.to_be_bytes());
        p[6] = 6;
        p[7] = 64;
        p[8..24].copy_from_slice(&src.octets());
        p[24..40].copy_from_slice(&dst.octets());
        p[40..42].copy_from_slice(&sport.to_be_bytes());
        p[42..44].copy_from_slice(&dport.to_be_bytes());
        p[52] = 6 << 4; // data offset 6 words
        p[53] = flags;
        p[60] = 2;
        p[61] = 4;
        p[62..64].copy_from_slice(&mss.to_be_bytes());
        fips::ipv6tun::tcp_mss::recalculate_l4_checksum(&mut p);
        p
    }

    fn mss_of(p: &[u8]) -> u16 {
        u16::from_be_bytes([p[62], p[63]])
    }

    const ME: &str = "fd00::1";
    const PEER: &str = "fd00::2";
    const STRANGER: &str = "fd00::3";

    /// The phone's SYN leaves with MSS at most 1220, and its flow is tracked.
    #[test]
    fn outbound_syn_is_clamped_and_tracked() {
        let f = filter::Firewall::new();
        let out = prepare_outbound(&f, &syn(ME.parse().unwrap(), 40000, STRANGER.parse().unwrap(), 443, 0x02, 1460));
        assert_eq!(mss_of(&out), MAX_MSS);
        let mut reply = syn(STRANGER.parse().unwrap(), 443, ME.parse().unwrap(), 40000, 0x12, 1460);
        assert!(admit_inbound(&f, &mut reply), "the SYN-ACK to our SYN is let in");
        assert_eq!(mss_of(&reply), MAX_MSS, "and clamped on the way in too");
        let mut small = syn(ME.parse().unwrap(), 40001, STRANGER.parse().unwrap(), 443, 0x02, 1000);
        small = prepare_outbound(&f, &small);
        assert_eq!(mss_of(&small), 1000, "only ever lowers");
    }

    /// A stranger can't open a flow; a configured peer can, clamped.
    #[test]
    fn inbound_from_strangers_is_dropped_and_peers_pass_clamped() {
        let f = filter::Firewall::new();
        f.set_allowed_peers([PEER.parse().unwrap()]);
        let mut from_stranger = syn(STRANGER.parse().unwrap(), 50000, ME.parse().unwrap(), 22, 0x02, 1460);
        assert!(!admit_inbound(&f, &mut from_stranger));
        let mut from_peer = syn(PEER.parse().unwrap(), 50000, ME.parse().unwrap(), 22, 0x02, 1460);
        assert!(admit_inbound(&f, &mut from_peer));
        assert_eq!(mss_of(&from_peer), MAX_MSS);
    }

    #[test]
    fn only_peers_on_the_inbound_list_may_open_flows() {
        let (a, b) = (generate_nsec(), generate_nsec());
        let (na, nb) = (npub_of(&a).unwrap(), npub_of(&b).unwrap());
        let peer = |n: &str| format!("  - npub: \"{n}\"\n    addresses:\n      - transport: udp\n        addr: \"127.0.0.1:9\"\n");
        let yaml = |inbound: &str| format!("{inbound}peers:\n{}{}", peer(&na), peer(&nb));
        // Both are peers; only A is on the list (B stands for a public node).
        let (cfg, list) = config::parse_with_inbound(&yaml(&format!("inbound_from: [\"{na}\"]\n"))).unwrap();
        assert_eq!(inbound_addresses(&cfg, &list), vec![address_of(&a).unwrap()]);
        // No list: nobody, though both are in peers:.
        let (cfg, list) = config::parse_with_inbound(&yaml("")).unwrap();
        assert!(inbound_addresses(&cfg, &list).is_empty());
        // On the list but not a peer (removed since): not trusted.
        let c = generate_nsec();
        let stale = vec![npub_of(&c).unwrap(), "npub1bad".into()];
        assert!(inbound_addresses(&cfg, &stale).is_empty());
    }

    #[test]
    fn stopped_status_json() {
        let j: serde_json::Value = serde_json::from_str(&Status::stopped().to_json()).unwrap();
        assert_eq!(j["running"], false);
        assert!(j.get("npub").is_none());
    }
}
