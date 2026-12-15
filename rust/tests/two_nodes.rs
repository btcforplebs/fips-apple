//! Real nodes on loopback UDP, through the public Rust API the C ABI wraps:
//! a packet the phone hands to node A comes out of node B's callback, and
//! the reply goes back; control, status, key checks and stop are exercised
//! on running nodes.

use std::net::{Ipv6Addr, UdpSocket};
use std::sync::mpsc::{Receiver, channel};
use std::time::{Duration, Instant};

use fipsnode::{FipsNode, SendError, generate_nsec, npub_of};

fn free_udp_port() -> u16 {
    UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

/// A local node: no Nostr, no DNS, loopback UDP, and `peers` as given.
fn yaml(port: u16, peers: &str) -> String {
    format!(
        r#"node:
  leaf_only: true
  rendezvous:
    nostr:
      enabled: false
dns:
  enabled: false
transports:
  udp:
    bind_addr: "127.0.0.1:{port}"
{peers}"#
    )
}

fn dial(npub: &str, port: u16) -> String {
    format!(
        "peers:\n  - npub: \"{npub}\"\n    addresses:\n      - transport: udp\n        addr: \"127.0.0.1:{port}\"\n    connect_policy: auto_connect\n"
    )
}

/// An IPv6/UDP packet from `src` to `dst`, port 40000 to 9, carrying `payload`.
fn packet(src: Ipv6Addr, dst: Ipv6Addr, payload: &[u8]) -> Vec<u8> {
    packet_ports(src, 40000, dst, 9, payload)
}

fn packet_ports(src: Ipv6Addr, sport: u16, dst: Ipv6Addr, dport: u16, payload: &[u8]) -> Vec<u8> {
    let udp_len = 8 + payload.len();
    let mut p = vec![0u8; 40 + udp_len];
    p[0] = 0x60;
    p[4..6].copy_from_slice(&(udp_len as u16).to_be_bytes());
    p[6] = 17;
    p[7] = 64;
    p[8..24].copy_from_slice(&src.octets());
    p[24..40].copy_from_slice(&dst.octets());
    p[40..42].copy_from_slice(&sport.to_be_bytes());
    p[42..44].copy_from_slice(&dport.to_be_bytes());
    p[44..46].copy_from_slice(&(udp_len as u16).to_be_bytes());
    p[48..].copy_from_slice(payload);
    p
}

fn sink() -> (fipsnode::PacketSink, Receiver<Vec<u8>>) {
    let (tx, rx) = channel();
    (Box::new(move |p: &[u8]| { let _ = tx.send(p.to_vec()); }), rx)
}

/// Send `payload` from `from` to `to` until `to_rx` shows it, or `within` passes.
fn reach(from: &FipsNode, to: &FipsNode, to_rx: &Receiver<Vec<u8>>, payload: &[u8], within: Duration) -> bool {
    reach_ports(from, 40000, to, 9, to_rx, payload, within)
}

fn reach_ports(from: &FipsNode, sport: u16, to: &FipsNode, dport: u16, to_rx: &Receiver<Vec<u8>>, payload: &[u8], within: Duration) -> bool {
    let end = Instant::now() + within;
    while Instant::now() < end {
        let _ = from.send_packet(&packet_ports(from.address(), sport, to.address(), dport, payload));
        let poll_end = Instant::now() + Duration::from_millis(250);
        while let Some(left) = poll_end.checked_duration_since(Instant::now()) {
            match to_rx.recv_timeout(left) {
                Ok(p) if p.len() >= 48 && p[8..24] == from.address().octets() && &p[48..] == payload => return true,
                Ok(_) => {}
                Err(_) => break,
            }
        }
    }
    false
}

struct Pair {
    a: FipsNode,
    a_rx: Receiver<Vec<u8>>,
    b: FipsNode,
    b_rx: Receiver<Vec<u8>>,
}

/// How B's config treats A.
#[derive(Clone, Copy)]
enum BSide {
    /// Not in B's peers: at all.
    Stranger,
    /// In B's peers: but not on its inbound list: what a public node in the
    /// starter config is.
    ListedNotTrusted,
    /// In peers: and on the inbound list: a peer the user added.
    Trusted,
}

/// `inbound_from:` naming `npub` (the tunnel writes this in; config.rs).
fn trust(npub: &str) -> String {
    format!("inbound_from: [\"{npub}\"]\n")
}

/// A dials B, and trusts it. Whether A may open flows to B's phone (the
/// inbound filter) is `b_side`.
fn pair_with(b_side: BSide) -> Pair {
    let (a_nsec, b_nsec) = (generate_nsec(), generate_nsec());
    let (a_port, b_port) = (free_udp_port(), free_udp_port());
    let (a_npub, b_npub) = (npub_of(&a_nsec).unwrap(), npub_of(&b_nsec).unwrap());
    let (b_sink, b_rx) = sink();
    let b_peers = match b_side {
        BSide::Stranger => "peers: []\n".into(),
        BSide::ListedNotTrusted => dial(&a_npub, a_port),
        BSide::Trusted => trust(&a_npub) + &dial(&a_npub, a_port),
    };
    let b = FipsNode::start(&b_nsec, &yaml(b_port, &b_peers), b_sink).expect("start b");
    let (a_sink, a_rx) = sink();
    let a = FipsNode::start(&a_nsec, &yaml(a_port, &(trust(&b_npub) + &dial(&b_npub, b_port))), a_sink).expect("start a");
    assert_eq!(a.npub(), a_npub, "node runs as the key it was given");
    Pair { a, a_rx, b, b_rx }
}

fn pair() -> Pair {
    pair_with(BSide::Trusted)
}

/// The inbound filter on real nodes: A can't open a flow to B's phone, but
/// once B's phone opens one to A, A's replies get in.
fn new_flows_from_a_are_dropped_but_replies_get_in(b_side: BSide) {
    let Pair { a, a_rx, b, b_rx } = pair_with(b_side);
    // B -> A first: A trusts B, so it lands; this also proves the link is up.
    assert!(reach_ports(&b, 5353, &a, 7000, &a_rx, b"hello", Duration::from_secs(20)), "B's packet never came out of A");
    // A opens its own flow to B: dropped at B, and counted.
    assert!(!reach_ports(&a, 41000, &b, 22, &b_rx, b"knock", Duration::from_secs(3)), "A's new flow reached B's phone");
    assert!(b.status().filtered_from_mesh > 0, "{:?}", b.status());
    // A answers B's flow (ports swapped): let in.
    assert!(reach_ports(&a, 7000, &b, 5353, &b_rx, b"reply", Duration::from_secs(10)), "the reply to B's flow was dropped");
}

#[test]
fn a_stranger_cannot_open_a_flow_but_replies_to_ours_get_in() {
    new_flows_from_a_are_dropped_but_replies_get_in(BSide::Stranger);
}

/// Tron 12-10: a public node in peers: (the starter's) is not "a peer you
/// added" and may not open flows to the phone.
#[test]
fn a_listed_peer_off_the_inbound_list_cannot_open_a_flow() {
    new_flows_from_a_are_dropped_but_replies_get_in(BSide::ListedNotTrusted);
}

/// MSS: a SYN with MSS 1460 sent by A's phone arrives at B's phone at 1220.
#[test]
fn a_syn_crosses_the_mesh_clamped_to_1220() {
    let Pair { a, a_rx: _a_rx, b, b_rx } = pair();
    assert!(reach(&a, &b, &b_rx, b"up", Duration::from_secs(20)), "link never came up");
    let mut syn = vec![0u8; 64];
    syn[0] = 0x60;
    syn[4..6].copy_from_slice(&24u16.to_be_bytes());
    syn[6] = 6;
    syn[7] = 64;
    syn[8..24].copy_from_slice(&a.address().octets());
    syn[24..40].copy_from_slice(&b.address().octets());
    syn[40..42].copy_from_slice(&40001u16.to_be_bytes());
    syn[42..44].copy_from_slice(&80u16.to_be_bytes());
    syn[52] = 6 << 4;
    syn[53] = 0x02;
    syn[60..64].copy_from_slice(&[2, 4, 0x05, 0xb4]); // MSS 1460
    let end = Instant::now() + Duration::from_secs(10);
    while Instant::now() < end {
        let _ = a.send_packet(&syn);
        if let Ok(p) = b_rx.recv_timeout(Duration::from_millis(300)) {
            if p.len() >= 64 && p[6] == 6 && p[42..44] == 80u16.to_be_bytes() {
                assert_eq!(u16::from_be_bytes([p[62], p[63]]), fipsnode::MAX_MSS, "{p:?}");
                assert_eq!(fipsnode::MAX_MSS, 1220);
                return;
            }
        }
    }
    panic!("the SYN never came out of B");
}

#[test]
fn packets_cross_the_mesh_both_ways_and_control_sees_the_peer() {
    let Pair { a, a_rx, b, b_rx } = pair();
    assert!(reach(&a, &b, &b_rx, b"ping", Duration::from_secs(20)), "A's packet never came out of B");
    assert!(reach(&b, &a, &a_rx, b"pong", Duration::from_secs(10)), "B's reply never came out of A");

    let sa = a.status();
    assert!(sa.running && sa.packets_to_mesh > 0 && sa.packets_from_mesh > 0, "{sa:?}");
    assert_eq!(sa.address.as_deref(), Some(a.address().to_string().as_str()));
    assert!(sa.mtu.unwrap() >= 1280, "{sa:?}");

    // show_peers on A lists B; the pass-through returns the node's own data.
    // Reads come from snapshots the node publishes on its tick, so B can be
    // missing for a moment after the session is up.
    let end = Instant::now() + Duration::from_secs(10);
    let peers = loop {
        let peers = a.control("show_peers", serde_json::Value::Null, Duration::from_secs(5)).unwrap();
        if peers.to_string().contains(b.npub()) || Instant::now() > end {
            break peers;
        }
        std::thread::sleep(Duration::from_millis(250));
    };
    assert!(peers.to_string().contains(b.npub()), "B not in A's show_peers: {peers}");
    a.control("show_status", serde_json::Value::Null, Duration::from_secs(5)).unwrap();

    // Commands outside the list never reach the node.
    let e = a.control("add_peer", serde_json::json!({ "npub": b.npub() }), Duration::from_secs(5)).unwrap_err();
    assert!(format!("{e:#}").contains("not allowed"), "{e:#}");
    assert!(a.control("show_peers", serde_json::json!([1]), Duration::from_secs(1)).is_err(), "params must be an object");

    a.network_changed();
    a.stop();
    b.stop();
}

#[test]
fn send_refuses_what_is_not_ipv6() {
    let nsec = generate_nsec();
    let (s, _rx) = sink();
    let n = FipsNode::start(&nsec, &yaml(free_udp_port(), "peers: []\n"), s).unwrap();
    assert_eq!(n.send_packet(&[0x45; 60]), Err(SendError::NotIpv6), "IPv4");
    assert_eq!(n.send_packet(&[0x60; 39]), Err(SendError::NotIpv6), "short");
    assert_eq!(n.status().rejected_to_mesh, 2);
    // A packet to an unknown mesh address is accepted and answered with
    // ICMPv6 unreachable, not dropped silently.
    let unknown: Ipv6Addr = "fd12:3456:789a::1".parse().unwrap();
    assert_eq!(n.send_packet(&packet(n.address(), unknown, b"x")), Ok(()));
    let icmp = _rx.recv_timeout(Duration::from_secs(5)).expect("no ICMPv6 answer");
    assert_eq!(icmp[6], 58, "next header is ICMPv6: {icmp:?}");
    assert_eq!(icmp[40], 1, "Destination Unreachable");
}

#[test]
fn bad_config_and_bad_key_do_not_start() {
    let (s, _) = sink();
    assert!(FipsNode::start("nsec1nope", "", s).is_err());
    let (s, _) = sink();
    let e = FipsNode::start(&generate_nsec(), "node:\n  identity:\n    nsec: x\n", s).err().expect("refused");
    assert!(format!("{e:#}").contains("mesh key"), "{e:#}");
}

#[test]
fn restart_keeps_the_npub_and_the_port_is_free_after_stop() {
    let nsec = generate_nsec();
    let port = free_udp_port();
    let (s, _) = sink();
    let n = FipsNode::start(&nsec, &yaml(port, "peers: []\n"), s).unwrap();
    let first = n.npub().to_string();
    drop(n);
    let (s, _) = sink();
    let n = FipsNode::start(&nsec, &yaml(port, "peers: []\n"), s).expect("same port after stop");
    assert_eq!(n.npub(), first);
}
