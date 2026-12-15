//! The Bluetooth lane's tunnel half (app/Radio + the tunnel's `radio` UDP
//! instance), on real nodes: A runs the YAML the iOS tunnel builds (main
//! IPv4 instance + non-accepting `radio`, plus an internet IPv4 peer), and dials B
//! with `connect {transport: "udp/radio", address: "[::1]:<relay>"}` exactly as
//! the bridge port does. The relay stands in for the BLE hop: it moves whole
//! datagrams between A's radio socket and B (Android's node).

use std::net::{Ipv6Addr, SocketAddr, UdpSocket};
use std::sync::mpsc::{Receiver, channel};
use std::time::{Duration, Instant};

use fipsnode::{FipsNode, generate_nsec, npub_of};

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

/// What RadioTransportYAML.inject makes of the iOS starter (droplet peer
/// replaced by a TEST-NET address that never answers).
const A_YAML: &str = r#"node:
  leaf_only: true
  rendezvous:
    nostr:
      enabled: false
dns:
  enabled: false
transports:
  udp:
    main:
      bind_addr: "0.0.0.0:0"
      advertise_on_nostr: false
      public: false
    radio:
      bind_addr: "[::]:0"
      mtu: 1400
      accept_connections: false
      advertise_on_nostr: false
      public: false
peers:
  - npub: "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73"
    addresses:
      - transport: udp
        addr: "192.0.2.1:2121"
    connect_policy: auto_connect
    via_nostr: false
"#;

fn transports(n: &FipsNode) -> Vec<serde_json::Value> {
    let t = n.control("show_transports", serde_json::Value::Null, Duration::from_secs(5)).unwrap();
    t["transports"].as_array().cloned().unwrap_or_default()
}

fn port_of(addr: &str) -> u16 { addr.rsplit(':').next().unwrap().parse().unwrap() }

#[test]
fn radio_instance_carries_a_relayed_link_and_never_the_internet() {
    let (a_nsec, b_nsec) = (generate_nsec(), generate_nsec());
    let b_sock = UdpSocket::bind("127.0.0.1:0").unwrap();
    let b_port = b_sock.local_addr().unwrap().port();
    drop(b_sock);
    let (b_sink, b_rx) = sink();
    let b_yaml = format!("inbound_from: [\"{a_npub}\"]\nnode:\n  leaf_only: true\n  rendezvous:\n    nostr:\n      enabled: false\ndns:\n  enabled: false\ntransports:\n  udp:\n    bind_addr: \"127.0.0.1:{b_port}\"\npeers:\n  - npub: \"{a_npub}\"\n    addresses:\n      - transport: udp\n        addr: \"127.0.0.1:1\"\n", a_npub = npub_of(&a_nsec).unwrap());
    let b = FipsNode::start(&b_nsec, &b_yaml, b_sink).expect("start b");
    let (a_sink, a_rx) = sink();
    let a = FipsNode::start(&a_nsec, A_YAML, a_sink).expect("A runs the tunnel's injected YAML");

    // The radio instance is up, IPv6, and the main instance is still IPv4.
    // Reads come from snapshots the node publishes on its tick.
    let end = Instant::now() + Duration::from_secs(10);
    let ts = loop {
        let ts = transports(&a);
        let ready = ts.iter().any(|t| t["name"] == "radio" && t["local_addr"].as_str().is_some_and(|s| !s.ends_with(":0")));
        if ready || Instant::now() > end { break ts; }
        std::thread::sleep(Duration::from_millis(200));
    };
    let radio = ts.iter().find(|t| t["name"] == "radio").unwrap_or_else(|| panic!("radio instance: {ts:?}")).clone();
    let main = ts.iter().find(|t| t["name"] == "main").expect("main instance").clone();
    let radio_addr = radio["local_addr"].as_str().unwrap().to_string();
    assert!(radio_addr.starts_with("[::]:"), "{radio}");
    assert!(main["local_addr"].as_str().unwrap().starts_with("0.0.0.0:"), "{main}");
    assert_eq!(radio["mtu"], 1400);
    let a_radio_port = port_of(&radio_addr);

    // The relay ("BLE hop"): [::1]:rp <-> B's socket, whole datagrams.
    let relay = UdpSocket::bind("[::1]:0").unwrap();
    let rp = relay.local_addr().unwrap().port();
    let toward_b = UdpSocket::bind("127.0.0.1:0").unwrap();
    relay.set_read_timeout(Some(Duration::from_millis(50))).unwrap();
    toward_b.set_read_timeout(Some(Duration::from_millis(50))).unwrap();
    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (from_a, to_b) = (std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0)), std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0)));
    let (r2, t2, s2, fa, tb) = (relay.try_clone().unwrap(), toward_b.try_clone().unwrap(), stop.clone(), from_a.clone(), to_b.clone());
    let pump = std::thread::spawn(move || {
        let mut buf = [0u8; 2048];
        let a_at: SocketAddr = format!("[::1]:{a_radio_port}").parse().unwrap();
        let b_at: SocketAddr = format!("127.0.0.1:{b_port}").parse().unwrap();
        while !s2.load(std::sync::atomic::Ordering::Relaxed) {
            if let Ok((n, src)) = r2.recv_from(&mut buf) {
                assert_eq!(src.port(), a_radio_port, "A must send to the relay from its radio socket");
                fa.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let _ = t2.send_to(&buf[..n], b_at);
            }
            if let Ok((n, _)) = t2.recv_from(&mut buf) {
                tb.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let _ = r2.send_to(&buf[..n], a_at);
            }
        }
    });

    // The bridge port's dial, verbatim shape.
    let params = serde_json::json!({ "npub": npub_of(&b_nsec).unwrap(), "address": format!("[::1]:{rp}"), "transport": "udp/radio" });
    a.control("connect", params, Duration::from_secs(10)).expect("connect over udp/radio");

    assert!(reach(&a, &b, &b_rx, b"over-ble", Duration::from_secs(20)), "A's packet never came out of B over the radio relay");
    // B (Android, which lists A so A could open flows to it) answers A's
    // flow; A's inbound filter lets the reply in.
    assert!(reach_ports(&b, 9, &a, 40000, &a_rx, b"back", Duration::from_secs(10)), "B's reply never came back over the radio relay");
    // But a new flow B opens to A is dropped: B is a Bluetooth neighbour, not
    // in A's peers: (the inbound filter, rust/src/filter.rs).
    assert!(!reach_ports(&b, 41000, &a, 22, &a_rx, b"knock", Duration::from_secs(3)), "a neighbour's new flow reached A's phone");
    assert!(a.status().filtered_from_mesh > 0, "{:?}", a.status());
    assert!(from_a.load(std::sync::atomic::Ordering::Relaxed) > 0 && to_b.load(std::sync::atomic::Ordering::Relaxed) > 0);

    // The bridge's `linked` rule on the real engine: B is a peer whose
    // active link's remote_addr is the relay, state connected.
    let b_npub = npub_of(&b_nsec).unwrap();
    let end = Instant::now() + Duration::from_secs(10);
    let peers = loop {   // snapshots publish on the node's tick
        let p = a.control("show_peers", serde_json::Value::Null, Duration::from_secs(5)).unwrap();
        if p.to_string().contains(b_npub.as_str()) || Instant::now() > end { break p; }
        std::thread::sleep(Duration::from_millis(250));
    };
    let link_id = peers["peers"].as_array().unwrap().iter()
        .find(|p| p["npub"] == b_npub.as_str()).expect("B is A's peer")["link_id"].as_u64().expect("link_id");
    let all_links = a.control("show_links", serde_json::Value::Null, Duration::from_secs(5)).unwrap();
    assert!(all_links["links"].as_array().unwrap().iter().any(|l|
        l["link_id"].as_u64() == Some(link_id) && l["remote_addr"] == format!("[::1]:{rp}").as_str() && l["state"] == "connected"),
        "B's link is not the relay link: {all_links}");

    // Tron M1: the radio socket is dual-stack on Darwin; strangers dialing it
    // on 127.0.0.1 or [::1] must get no link (accept_connections: false).
    for (bind, target) in [("127.0.0.1:0", format!("127.0.0.1:{a_radio_port}")), ("[::1]:0", format!("[::1]:{a_radio_port}"))] {
        let c_nsec = generate_nsec();
        let (c_sink, _c_rx) = sink();
        let c_yaml = format!("node:\n  leaf_only: true\n  rendezvous:\n    nostr:\n      enabled: false\ndns:\n  enabled: false\ntransports:\n  udp:\n    bind_addr: \"{bind}\"\npeers:\n  - npub: \"{}\"\n    addresses:\n      - transport: udp\n        addr: \"{target}\"\n    connect_policy: auto_connect\n", a.npub());
        let c = FipsNode::start(&c_nsec, &c_yaml, c_sink).expect("start stranger");
        assert!(!reach(&c, &a, &a_rx, b"stranger", Duration::from_secs(8)), "a stranger got a link on A's radio socket via {target}");
        let ap = a.control("show_peers", serde_json::Value::Null, Duration::from_secs(5)).unwrap();
        assert!(!ap.to_string().contains(&npub_of(&c_nsec).unwrap()), "stranger {target} became A's peer: {ap}");
        c.stop();
    }

    // The internet peer (IPv4) was never offered to the radio socket: every
    // datagram the relay saw came from A's radio port to B's npub, and A's
    // radio socket can't send to an IPv4 address at all. Check A's links:
    // the TEST-NET peer, if listed, is not on the radio instance.
    let links = a.control("show_links", serde_json::Value::Null, Duration::from_secs(5)).unwrap();
    for l in links["links"].as_array().cloned().unwrap_or_default() {
        if l.to_string().contains("192.0.2.1") {
            assert_ne!(l["transport_name"], "radio", "internet peer on the radio instance: {l}");
        }
    }

    stop.store(true, std::sync::atomic::Ordering::Relaxed);
    pump.join().unwrap();
    a.stop();
    b.stop();
}
