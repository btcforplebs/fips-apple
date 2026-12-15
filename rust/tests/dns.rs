//! `.fips` names through a real node, the way the packet tunnel sees them:
//! the phone's resolver sends an IPv6/UDP query to the in-tunnel resolver,
//! it goes in with `send_packet`, and the answer comes out of the packet
//! callback. One node on loopback, no peers and no relays.

use std::net::{Ipv6Addr, UdpSocket};
use std::sync::mpsc::{Receiver, channel};
use std::time::{Duration, Instant};

use fipsnode::dns::RESOLVER;
use fipsnode::{FipsNode, address_of, generate_nsec, npub_of};

const AAAA: u16 = 28;
const A: u16 = 1;
const NOERROR: u8 = 0;
const SERVFAIL: u8 = 2;
const NXDOMAIN: u8 = 3;

fn yaml(dns: &str) -> String {
    let port = UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    format!(
        r#"node:
  leaf_only: true
  rendezvous:
    nostr:
      enabled: false
{dns}transports:
  udp:
    bind_addr: "127.0.0.1:{port}"
peers: []
"#
    )
}

fn start(dns: &str) -> (FipsNode, Receiver<Vec<u8>>) {
    let (tx, rx) = channel();
    let sink: fipsnode::PacketSink = Box::new(move |p: &[u8]| {
        let _ = tx.send(p.to_vec());
    });
    (FipsNode::start(&generate_nsec(), &yaml(dns), sink).expect("start"), rx)
}

/// A DNS query for `name`, as a stub resolver sends it (RD set).
fn question(id: u16, name: &str, qtype: u16) -> Vec<u8> {
    let mut q = id.to_be_bytes().to_vec();
    q.extend_from_slice(&[0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
    for label in name.split('.') {
        q.push(label.len() as u8);
        q.extend_from_slice(label.as_bytes());
    }
    q.push(0);
    q.extend_from_slice(&qtype.to_be_bytes());
    q.extend_from_slice(&[0, 1]);
    q
}

/// The query as the IPv6/UDP packet iOS writes into the tunnel.
fn packet(from: Ipv6Addr, from_port: u16, payload: &[u8]) -> Vec<u8> {
    let udp_len = 8 + payload.len();
    let mut p = vec![0u8; 40 + udp_len];
    p[0] = 0x60;
    p[4..6].copy_from_slice(&(udp_len as u16).to_be_bytes());
    p[6] = 17;
    p[7] = 64;
    p[8..24].copy_from_slice(&from.octets());
    p[24..40].copy_from_slice(&RESOLVER.octets());
    p[40..42].copy_from_slice(&from_port.to_be_bytes());
    p[42..44].copy_from_slice(&53u16.to_be_bytes());
    p[44..46].copy_from_slice(&(udp_len as u16).to_be_bytes());
    p[48..].copy_from_slice(payload);
    p
}

struct Answer {
    rcode: u8,
    answers: u16,
    /// The last 16 bytes: the address, when there is one AAAA record.
    tail: [u8; 16],
}

/// Ask through the node and wait for the answer with this id.
fn ask(node: &FipsNode, rx: &Receiver<Vec<u8>>, id: u16, name: &str, qtype: u16) -> Answer {
    let port = 40000 + id;
    node.send_packet(&packet(node.address(), port, &question(id, name, qtype))).expect("send");
    let end = Instant::now() + Duration::from_secs(10);
    while let Some(left) = end.checked_duration_since(Instant::now()) {
        let Ok(p) = rx.recv_timeout(left) else { break };
        if p.len() < 60 || p[6] != 17 || p[48..50] != id.to_be_bytes() {
            continue;
        }
        assert_eq!(p[8..24], RESOLVER.octets(), "the answer comes from the resolver");
        assert_eq!(p[24..40], node.address().octets(), "to the phone's own address");
        assert_eq!(u16::from_be_bytes([p[40], p[41]]), 53);
        assert_eq!(u16::from_be_bytes([p[42], p[43]]), port, "to the port that asked");
        assert_ne!(&p[46..48], &[0, 0], "with a UDP checksum");
        assert_ne!(p[50] & 0x80, 0, "a response");
        return Answer {
            rcode: p[51] & 0x0f,
            answers: u16::from_be_bytes([p[54], p[55]]),
            tail: p[p.len() - 16..].try_into().unwrap(),
        };
    }
    panic!("no answer for {name}");
}

fn knows(node: &FipsNode, npub: &str) -> bool {
    let cache = node.control("show_identity_cache", serde_json::Value::Null, Duration::from_secs(5)).expect("show_identity_cache");
    cache["entries"].as_array().is_some_and(|e| e.iter().any(|e| e["npub"] == npub))
}

#[test]
fn an_npub_name_gets_its_address_and_the_node_learns_the_key() {
    let (node, rx) = start("");
    assert_eq!(node.status().dns_server.as_deref(), Some("fd00::53"), "{:?}", node.status());
    let before = node.status().packets_to_mesh;

    // A node this one has never heard of.
    let other = generate_nsec();
    let npub = npub_of(&other).unwrap();
    assert!(!knows(&node, &npub), "the key is known before the lookup, so this proves nothing");

    let a = ask(&node, &rx, 1, &format!("{npub}.fips"), AAAA);
    assert_eq!((a.rcode, a.answers), (NOERROR, 1));
    assert_eq!(Ipv6Addr::from(a.tail), address_of(&other).unwrap(), "the npub's own fd address");
    assert_eq!(a.tail[0], 0xfd);

    // The lookup is what lets the node route to that address: reads come
    // from snapshots the node publishes on its tick, so allow it a moment.
    let end = Instant::now() + Duration::from_secs(10);
    while !knows(&node, &npub) {
        assert!(Instant::now() < end, "the node never learned the key behind the name");
        std::thread::sleep(Duration::from_millis(200));
    }

    // Upper case, as a user may type it.
    let a = ask(&node, &rx, 2, &format!("{}.FIPS", npub.to_uppercase()), AAAA);
    assert_eq!((a.rcode, a.answers), (NOERROR, 1));
    assert_eq!(Ipv6Addr::from(a.tail), address_of(&other).unwrap());

    // The name exists but has no IPv4 address: an empty answer, not NXDOMAIN.
    let a = ask(&node, &rx, 3, &format!("{npub}.fips"), A);
    assert_eq!((a.rcode, a.answers), (NOERROR, 0));

    assert_eq!(node.status().packets_to_mesh, before, "a query went into the mesh");
}

#[test]
fn every_other_name_is_nxdomain() {
    let (node, rx) = start("dns:\n  enabled: true\n");
    let npub = npub_of(&generate_nsec()).unwrap();
    for (id, name) in [
        "nosuchname.fips".to_string(),
        "npub1notakey.fips".to_string(),
        "example.com".to_string(),
        "fips".to_string(),
        format!("www.{npub}.fips"),
        format!("{npub}.fips.example.com"),
    ]
    .iter()
    .enumerate()
    {
        for qtype in [AAAA, A] {
            let a = ask(&node, &rx, 10 + 2 * id as u16 + (qtype == A) as u16, name, qtype);
            assert_eq!((a.rcode, a.answers), (NXDOMAIN, 0), "{name} type {qtype}");
        }
    }
}

#[test]
fn with_dns_off_names_fail_at_once_and_stay_in_the_tunnel() {
    let (node, rx) = start("dns:\n  enabled: false\n");
    assert_eq!(node.status().dns_server, None, "no resolver to give iOS");
    let npub = npub_of(&generate_nsec()).unwrap();
    let a = ask(&node, &rx, 30, &format!("{npub}.fips"), AAAA);
    assert_eq!((a.rcode, a.answers), (SERVFAIL, 0));
    assert_eq!(node.status().packets_to_mesh, 0, "the query went into the mesh");
}

#[test]
fn other_packets_to_the_resolver_address_are_the_nodes_to_refuse() {
    let (node, _rx) = start("");
    // UDP to another port: not a query, so the node takes it (and counts it).
    let mut p = packet(node.address(), 40001, b"not dns");
    p[42..44].copy_from_slice(&9u16.to_be_bytes());
    node.send_packet(&p).expect("send");
    assert_eq!(node.status().packets_to_mesh, 1);
}
